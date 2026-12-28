//! The second gear: `to-zig: name` writes a word, and the words it calls, as Zig
//! functions, builds them, and lets the word run as that. The stack is gone: each place on
//! it is a variable. Numbers, strings and maps of known type are plain Zig; any other
//! value is carried as it is, and what there is no Zig for is done by the interpreter's
//! own word, so the code does what the word did.
const std = @import("std");
const builtin = @import("builtin");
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
const strings = @import("strings.zig");
const fibers = @import("fibers.zig");
const jit = @import("jit.zig");
const prims = @import("prims.zig");
const tasks = @import("tasks.zig");
const abi = @import("abi");
const rt = @import("gear_rt.zig");
const Slot = abi.Slot;
const Kind = rt.Kind;
const rational = @import("rational.zig");

const rt_src = @embedFile("gear_rt.zig");
const abi_src = @embedFile("native_abi.zig");
const rational_src = @embedFile("rational.zig");
const gpa = std.heap.page_allocator;

comptime {
    // a value is carried through the code as gear_rt.Val
    std.debug.assert(@sizeOf(Value) <= @sizeOf(rt.Val) and @alignOf(Value) <= @alignOf(rt.Val));
}

/// translated frames on the machine stack at once; deeper is left to the interpreter
const max_depth = 1500;

const poll_text = "if (polls) rt.poll(h);";

/// what `lambda` calls the word it makes of a quotation
const quotation_name = "quotation";

/// what the code knows of a value: its type, and for some what it is
const Ty = struct {
    kind: Tag,
    k: Kind = .int,
    v: Kind = .int,
    /// for certain an error or `ok`, as a word that can fail leaves
    outcome: bool = false,
    /// a value written in the word, or a quotation with values curried onto it
    known: ?Value = null,
    curried: u8 = 0,
    /// of a buffer
    elem: records.FieldKind = .u8,
    /// of a struct held as its fields: which shape; of a map of the word's own: its local
    n: u32 = 0,
    /// a map of the word's own just changed, on its way back into its local
    moved: bool = false,
    /// the Zig type of a buffer or a struct
    zname: []const u8 = "",

    const Tag = enum { int, float, boolean, str, map, rat, any, buffer, record, dict };
    const int: Ty = .{ .kind = .int };
    const float: Ty = .{ .kind = .float };
    const flag: Ty = .{ .kind = .boolean };
    const text: Ty = .{ .kind = .str };
    const any: Ty = .{ .kind = .any };
    const ratio: Ty = .{ .kind = .rat };

    /// held in the same kind of variable
    fn eql(a: Ty, b: Ty) bool {
        if (a.kind != b.kind) return false;
        return switch (a.kind) {
            .map => a.k == b.k and a.v == b.v,
            .buffer => a.elem == b.elem,
            .record, .dict => a.n == b.n,
            else => true,
        };
    }
    fn zig(t: Ty) []const u8 {
        return switch (t.kind) {
            .int => "i64",
            .float => "f64",
            .boolean => "bool",
            .str => "[]const u8",
            .map => "*const anyopaque",
            .any => "rt.Val",
            .rat => "rt.Rat",
            .dict => "rt.Dict",
            .buffer, .record => t.zname,
        };
    }
    /// a tag that keeps variables of different types apart
    fn tag(t: Ty, a: std.mem.Allocator) Error![]const u8 {
        switch (t.kind) {
            .int => return "i",
            .float => return "f",
            .boolean => return "b",
            .str => return "s",
            .rat => return "q",
            .any => return "v",
            .buffer => return std.fmt.allocPrint(a, "B{s}", .{@tagName(t.elem)}),
            .record => return std.fmt.allocPrint(a, "R{d}", .{t.n}),
            .dict => return std.fmt.allocPrint(a, "D{d}", .{t.n}),
            .map => {},
        }
        const letters = "ifbsmq";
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
        t.outcome = a.outcome and b.outcome;
        const kept = a.known != null and b.known != null and std.meta.eql(a.known.?, b.known.?) and a.curried == b.curried;
        t.known = if (kept) a.known else null;
        t.curried = if (kept) a.curried else 0;
        return t;
    }
    fn same(a: Ty, b: Ty) bool {
        return a.eql(b) and a.moved == b.moved and a.outcome == b.outcome and (a.known == null) == (b.known == null) and a.curried == b.curried;
    }
};

pub const Gear = struct {
    /// what was translated: the word's own code, which still runs when this cannot
    code: *const Code,
    /// null while it is still being built
    entry: std.atomic.Value(?Entry_) = .init(null),
    /// where a build in the background puts it
    later: ?*const std.atomic.Value(?Entry_) = null,
    in: []const Ty,
    out: []const Ty,
    /// the words written into the code or counted on by it, as they were then
    deps: []const Dep,
    /// the values and words the code asks for by number
    consts: []const rt.Val,
    calls: []const *Word,
    matches: []const *const vm_mod.Match,
    shapes: []const Shape,
    source: []const u8,
    /// has it anything to stop for: a loop, or a word of the interpreter's?
    stops: bool,
    /// the translation for other kinds of values, where there is one
    next: ?*const Gear = null,
    /// for one that nobody asked for: is it the faster?
    trial: ?*Trial = null,

    fn rejected(g: *const Gear) bool {
        return if (g.trial) |t| t.verdict == .old else false;
    }
};
/// What calls took, of the word as it was and of its translation (auto.zig).
pub const Trial = struct {
    verdict: enum { open, old, zig } = .open,
    calls: [2]u32 = @splat(0),
    nanos: [2]u64 = @splat(0),
};
const Entry_ = *const fn (*rt.Host, [*]const rt.Val, [*]rt.Val, u32) callconv(.c) u32;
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
    /// with no signature: what it is taken to leave where it calls itself, and how often
    /// that was wrong
    guess: ?[]const Ty = null,
    guesses: u32 = 0,
    /// a word of the interpreter's that the code calls, if it calls one
    calls_out: ?[]const u8 = null,
    /// the one that makes the code slower than the compiler's, if any does
    slow: ?[]const u8 = null,
    text: []const u8 = "",
};

const Failed = Error || error{ Underflow, Loosen };

/// a struct held as its fields
const Shape = struct { type: *const records.Type, fields: []const Ty, of: u32 };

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
    shapes: std.ArrayList(Shape) = .empty,
    /// keep maps as Pastiche's, when a table of the word's own did not work out
    no_dicts: bool = false,
    /// code gone through that does not look at the whole stack
    modest: std.AutoHashMapUnmanaged(*const Code, void) = .empty,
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

    /// the code is out of date once `word` is defined again
    fn depend(w: *Writer, word: *const Word) Error!void {
        if (word == w.root or w.vm.kernel.words.get(word.name) == word) return;
        for (w.deps.items) |d| if (d.word == word) return;
        try w.deps.append(w.a, .{ .word = word, .impl = word.impl });
    }

    /// Does running `code` come to a word that looks at the whole stack?
    fn looksDown(w: *Writer, code: *const Code) Error!?[]const u8 {
        if ((try w.modest.getOrPut(w.a, code)).found_existing) return null;
        for (code.ops) |op| switch (op) {
            .push => |v| if (try w.valueLooksDown(v)) |found| return found,
            .call => |word| if (try w.wordLooksDown(word)) |found| return found,
            else => {},
        };
        return null;
    }
    fn wordLooksDown(w: *Writer, word: *const Word) Error!?[]const u8 {
        if (w.vm.kernel.words.get(word.name) == word and (std.mem.eql(u8, word.name, "depth") or std.mem.eql(u8, word.name, ".s"))) return word.name;
        try w.depend(word);
        const found = switch (word.impl) {
            .code => |c| try w.looksDown(c),
            .closure => |q| try w.valueLooksDown(.{ .quot = q }),
            else => null,
        };
        // asked for again, it has to say so again
        if (found != null and word.impl == .code) _ = w.modest.remove(word.impl.code);
        return found;
    }
    fn valueLooksDown(w: *Writer, v: Value) Error!?[]const u8 {
        switch (v) {
            .quot => |q| {
                for (q.curried) |x| if (try w.valueLooksDown(x)) |found| return found;
                const found = try w.looksDown(q.code);
                if (found != null) _ = w.modest.remove(q.code);
                return found;
            },
            .word => |x| return w.wordLooksDown(x),
            else => return null,
        }
    }

    /// Can what `code` runs leave with an error by `try`, whatever its signature says?
    fn mayFail(w: *Writer, code: *const Code, seen: *std.AutoHashMapUnmanaged(*const Code, void)) Error!bool {
        if ((try seen.getOrPut(w.a, code)).found_existing) return false;
        for (code.ops) |op| switch (op) {
            .@"try" => return true,
            .push => |v| if (v == .quot and try w.mayFail(v.quot.code, seen)) return true,
            .call => |word| if (try w.wordMayFail(word, seen)) return true,
            else => {},
        };
        return false;
    }
    fn wordMayFail(w: *Writer, word: *const Word, seen: *std.AutoHashMapUnmanaged(*const Code, void)) Error!bool {
        try w.depend(word);
        return switch (word.impl) {
            .code => |c| w.mayFail(c, seen),
            .closure => |q| w.mayFail(q.code, seen),
            else => false,
        };
    }

    /// the function for `word` given these arguments, written once
    fn job(w: *Writer, word: *Word, code: *const Code, in: []const Ty) Failed!usize {
        next: for (w.jobs.items, 0..) |j, i| {
            if (j.code != code or j.in.len != in.len) continue;
            for (j.in, in) |x, y| if (!x.eql(y)) continue :next;
            // a word that calls itself is only known by what it says it leaves
            if (j.text.len == 0) {
                if (j.out == null) j.out = if (word.sig != null) try w.declared(word, false, j.loose) else try w.guessed(j);
                j.recursed = true;
            }
            return i;
        }
        const j = try w.a.create(Job);
        const plain = try w.a.dupe(Ty, in);
        for (plain) |*t| {
            if (t.kind == .dict) return w.refuse("{s}: a table of its own cannot be handed on", .{word.name});
            t.known = null;
            t.curried = 0;
        }
        j.* = .{ .word = word, .code = code, .in = plain };
        const at = w.jobs.items.len;
        try w.jobs.append(w.a, j);
        errdefer w.jobs.shrinkRetainingCapacity(at);
        while (true) {
            w.body(j, at) catch |e| switch (e) {
                error.Loosen => {
                    w.jobs.shrinkRetainingCapacity(at + 1);
                    if (word.sig == null) j.guesses += 1 else if (j.loose) return w.refuse("{s} does not leave what it says", .{word.name});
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

    /// What a word with no signature leaves, as it says nothing of itself: whole numbers,
    /// then what its body left when it was taken for that, then anything.
    fn guessed(w: *Writer, j: *Job) Error![]const Ty {
        if (j.guess) |g| return g;
        const n = w.arity(j.word) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.Failed;
        const g = try w.a.alloc(Ty, n.out);
        @memset(g, .int);
        return g;
    }

    /// What the word to be translated takes: as it was `given`, or else as it says.
    fn taken(w: *Writer, word: *Word, given: ?[]const Value) Error![]const Ty {
        const said = if (word.sig != null) try w.declared(word, true, false) else null;
        const values = given orelse return said orelse w.declared(word, true, false);
        const n = if (said) |s| s.len else (w.arity(word) catch return error.Failed).in;
        const out = try w.a.alloc(Ty, n);
        for (out, values[values.len - n ..], 0..) |*t, v, i| {
            t.* = try w.typeOf(v);
            if (t.kind == .any) if (said) |s| if (v == .map and s[i].kind == .map) {
                // an empty one, perhaps
                t.* = s[i];
            };
        }
        return out;
    }

    /// The type of a value the word was given.
    fn typeOf(w: *Writer, v: Value) Error!Ty {
        if (v == .record) {
            if (v.record.type.is_union) return .any;
            const fields = try w.a.alloc(Ty, v.record.values.len);
            for (fields, v.record.values) |*f, x| {
                f.* = .of(kindOf(x) orelse return .any);
            }
            return w.shape(v.record.type, fields, null);
        }
        if (v != .map) return .of(kindOf(v) orelse return .any);
        // one kind of key, and one of value
        const key = kindOfMark(v.map.marks & 0xff) orelse return .any;
        const value = kindOfMark(v.map.marks >> 8) orelse return .any;
        return .{ .kind = .map, .k = key, .v = value };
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
            if (std.mem.eql(u8, t, "--")) after = true else if (after != takes) try out.append(w.a, try w.structNamed(t, loose) orelse written(t, loose));
        }
        if (out.items.len != if (takes) sig.in.len else sig.out.len) return w.refuse("{s}: its signature {s} is not understood yet", .{ word.name, sig.text });
        return out.items;
    }

    /// the shape of `type` with fields of these types, one for each
    fn shape(w: *Writer, t: *const records.Type, fields: []const Ty, of: ?u32) Error!Ty {
        const number = for (w.shapes.items, 0..) |had, i| {
            if (had.type != t) continue;
            for (had.fields, fields) |x, y| {
                if (!x.eql(y)) break;
            } else break i;
        } else made: {
            // a record of the type, for making one of it again
            const template = of orelse fresh: {
                const r = try w.vm.a.create(records.Record);
                r.* = .{ .type = t, .values = &.{} };
                break :fresh try w.index(&w.consts, Value{ .record = r });
            };
            try w.shapes.append(w.a, .{ .type = t, .fields = fields, .of = template });
            break :made w.shapes.items.len - 1;
        };
        return .{ .kind = .record, .n = @intCast(number), .zname = try std.fmt.allocPrint(w.a, "S{d}", .{number}) };
    }

    /// a declared struct whose fields all have a Zig type; a `num` field is taken for whole
    fn structNamed(w: *Writer, name: []const u8, loose: bool) Error!?Ty {
        const t = w.vm.structs.get(name) orelse return null;
        if (t.is_union) return null;
        const fields = try w.a.alloc(Ty, t.fields.len);
        for (fields, t.kinds) |*f, k| f.* = switch (k) {
            .num => if (loose) return null else .int,
            .i8, .i16, .i32, .i64, .u4, .u7, .u8, .u16, .u32, .u64 => .int,
            .f32, .f64 => .float,
            .bool => .flag,
            .str => .text,
            .r32, .r64, .r128 => .ratio,
            else => return null,
        };
        return try w.shape(t, fields, null);
    }

    /// the Zig struct of shape `n` from the value `x`
    fn unpack(w: *Writer, x: []const u8, n: u32) Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        try out.print(w.a, "S{d}{{ ", .{n});
        for (w.shapes.items[n].fields, 0..) |f, k| {
            const kind = f.scalar();
            try out.print(w.a, ".f{d} = {s}((try rt.unbox(h, try rt.field(h, {s}, {d}, {d}), .{s}))){s}, ", .{ k, opener(kind), x, k, w.shapes.items[n].of, @tagName(kind), closer(kind) });
        }
        try out.appendSlice(w.a, "}");
        return out.items;
    }

    fn written(t: []const u8, loose: bool) Ty {
        const eq = std.mem.eql;
        if (eq(u8, t, "num")) return if (loose) .any else .int;
        if (eq(u8, t, "f64") or eq(u8, t, "f32")) return .float;
        if (eq(u8, t, "bool")) return .flag;
        if (eq(u8, t, "str")) return .text;
        if (eq(u8, t, "ok")) return .{ .kind = .any, .outcome = true };
        if (eq(u8, t, "r32") or eq(u8, t, "r64") or eq(u8, t, "r128")) return .ratio;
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
        // where the text is entered from elsewhere, and where each op goes on
        const leaders = try w.a.alloc(bool, ops.len + 1);
        @memset(leaders, false);
        const goes_on = try w.a.alloc(usize, ops.len);
        for (goes_on, 1..) |*g, next| g.* = next;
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
                if (try w.meet(&states[to.pc], to.state, j)) try work.append(w.a, to.pc);
            }
            // `continue :sw` needs its case, also when that is the next op
            for (step.jumps.items) |to| leaders[to] = true;
            goes_on[pc] = step.skips_to orelse pc + 1;
        }
        // an op that took those after it goes round them when they are reached another way
        const around_them = try w.a.alloc(bool, ops.len);
        for (around_them, goes_on, 0..) |*x, to, pc| {
            x.* = for (states[pc + 1 .. to]) |s| {
                if (s != null) break states[pc] != null;
            } else false;
            if (x.*) leaders[to] = true;
        }
        const end = states[ops.len];
        if (j.recursed) {
            const said = j.out.?;
            if (end) |e| {
                if (said.len != e.stack.len) return w.refuse("{s} does not leave what it says", .{j.word.name});
                if (j.word.sig == null) for (said, e.stack) |x, y| if (!x.eql(y) and x.kind != .any) {
                    const g = try w.a.dupe(Ty, e.stack);
                    for (g, said) |*t, had| {
                        if (j.guesses > 0 and !t.eql(had)) t.* = .any;
                        t.known = null;
                        t.curried = 0;
                    }
                    j.guess = g;
                    return error.Loosen;
                };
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
                const one = j.out.?.len == 1;
                try code.appendSlice(w.a, if (one) "            return " else "            return .{ ");
                for (state.stack, j.out.?, 0..) |t, said, d| {
                    const n = try step.name('s', d, t);
                    try code.print(w.a, "{s}{s}", .{ try step.convert(n, t, said), if (one) "" else ", " });
                }
                try code.appendSlice(w.a, if (one) ";\n" else "};\n");
                open = false;
                continue;
            }
            try step.run(pc, state);
            open = step.falls;
            if (step.falls) {
                if (step.after) |now| try step.edge(now, goes_on[pc]);
                if (around_them[pc]) {
                    try step.line("continue :sw {d};", .{goes_on[pc]});
                    open = false;
                }
            }
            try code.appendSlice(w.a, step.text.items);
        }
        // a word that never comes to its end, as one that always fails
        if (switched) try code.appendSlice(w.a, "        },\n        else => unreachable,\n    }\n");

        var head: Step = .{ .w = w, .j = j, .vars = &vars, .states = states, .final = true };
        var out: std.ArrayList(u8) = .empty;
        // one value is returned as it is: a struct around it goes through memory
        const one = j.out.?.len == 1;
        try out.print(w.a, "\n// {s}\nconst R{d} = {s}", .{ j.word.name, number, if (one) "" else "struct { " });
        for (j.out.?) |t| try out.print(w.a, "{s}{s}", .{ t.zig(), if (one) "" else ", " });
        try out.appendSlice(w.a, if (one) ";\n" else "};\n");
        // too deep for the machine stack: the interpreter goes on, on its own.
        // Apart from the function, which would otherwise carry its frame
        try out.print(w.a, "noinline fn deep{d}(h: *rt.Host, depth: u32", .{number});
        for (j.in, 0..) |t, i| try out.print(w.a, ", a{d}: {s}", .{ i, t.zig() });
        try out.print(w.a, ") R{d} {{\n    @branchHint(.cold);\n    _ = &h;\n", .{number});
        for (0..j.in.len) |i| try out.print(w.a, "    _ = &a{d};\n", .{i});
        try out.appendSlice(w.a, "    const a = [_]rt.Val{ ");
        for (j.in, 0..) |t, i| {
            const n = try std.fmt.allocPrint(w.a, "a{d}", .{i});
            if (t.kind == .dict) continue;
            try out.print(w.a, "{s}, ", .{try head.convert(n, t, .any)});
        }
        try out.print(w.a, "}};\n    var r: [{d}]rt.Val = undefined;\n    try rt.call(h, {d}, depth, &a, &r, false);\n    return {s}", .{ j.out.?.len, try w.index(&w.calls, j.word), if (one) "" else ".{ " });
        for (j.out.?, 0..) |t, i| {
            const n = try std.fmt.allocPrint(w.a, "r[{d}]", .{i});
            try out.print(w.a, "{s}{s}", .{ try head.convert(n, .any, t), if (one) "" else ", " });
        }
        try out.appendSlice(w.a, if (one) ";\n}\n" else "};\n}\n");
        try out.print(w.a, "fn f{d}(h: *rt.Host, depth: u32", .{number});
        for (j.in, 0..) |t, i| try out.print(w.a, ", a{d}: {s}", .{ i, t.zig() });
        try out.print(w.a, ") R{d} {{\n    _ = &h;\n    if (depth > {d}) return deep{d}(h, depth", .{ number, max_depth, number });
        for (0..j.in.len) |i| try out.print(w.a, ", a{d}", .{i});
        try out.appendSlice(w.a, ");\n");
        for (j.out.?) |t| if (t.kind == .dict) return w.refuse("{s}: a table of its own cannot be left", .{j.word.name});
        for (j.in, 0..) |t, i| _ = try head.name('s', i, t);
        for (vars.keys(), vars.values()) |name, t| if (t.kind == .dict) {
            if (name[0] == 'l') try out.print(w.a, "    var {s}: rt.Dict = .empty;\n    defer {s}.deinit(rt.gpa);\n", .{ name, name });
        } else try out.print(w.a, "    var {s}: {s} = undefined;\n    _ = &{s};\n", .{ name, t.zig(), name });
        for (j.in, 0..) |t, i| try out.print(w.a, "    {s} = a{d};\n", .{ try head.name('s', i, t), i });
        try out.appendSlice(w.a, code.items);
        try out.appendSlice(w.a, "}\n");
        var labels: u32 = 0;
        j.text = try w.withoutErrors(out.items, number, &labels);
    }

    /// A Zig error returned through every call costs more than the work of a small word.
    /// So the body is written with `try`, and here each becomes: note why in the host
    /// and leave; after a call of a translated function, look whether it did.
    fn withoutErrors(w: *Writer, text: []const u8, number: usize, labels: *u32) Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < text.len) {
            const rest = text[i..];
            const starts = i == 0 or !(std.ascii.isAlphanumeric(text[i - 1]) or text[i - 1] == '_');
            if (rest[0] == '"') {
                const end = afterString(text, i);
                try out.appendSlice(w.a, text[i..end]);
                i = end;
            } else if (std.mem.startsWith(u8, rest, "//")) {
                const end = std.mem.indexOfScalarPos(u8, text, i, '\n') orelse text.len;
                try out.appendSlice(w.a, text[i..end]);
                i = end;
            } else if (starts and std.mem.startsWith(u8, rest, "try ")) {
                // `try name(...)`
                const from = i + 4;
                var at = std.mem.indexOfScalarPos(u8, text, from, '(').?;
                const callee = text[from..at];
                var depth: u32 = 0;
                while (true) {
                    switch (text[at]) {
                        '"' => {
                            at = afterString(text, at);
                            continue;
                        },
                        '(' => depth += 1,
                        ')' => depth -= 1,
                        else => {},
                    }
                    at += 1;
                    if (depth == 0) break;
                }
                const call = try w.withoutErrors(text[from..at], number, labels);
                if (callee[0] == 'f' and callee.len > 1 and std.ascii.isDigit(callee[1])) {
                    labels.* += 1;
                    try out.print(w.a, "(c{d}: {{ const v = {s}; if (h.failed != 0) return undefined; break :c{d} v; }})", .{ labels.*, call, labels.* });
                } else try out.print(w.a, "({s} catch |e| return rt.stop(h, R{d}, e))", .{ call, number });
                i = at;
            } else if (starts and std.mem.startsWith(u8, rest, "return error.")) {
                var at = i + "return error.".len;
                while (at < text.len and std.ascii.isAlphabetic(text[at])) at += 1;
                try out.print(w.a, "return rt.stop(h, R{d}, {s})", .{ number, text[i + "return ".len .. at] });
                i = at;
            } else if (starts and std.mem.startsWith(u8, rest, "else return e;")) {
                try out.print(w.a, "else return rt.stop(h, R{d}, e);", .{number});
                i += "else return e;".len;
            } else {
                try out.append(w.a, rest[0]);
                i += 1;
            }
        }
        return out.items;
    }

    /// past the string that starts at `from`
    fn afterString(text: []const u8, from: usize) usize {
        var i = from + 1;
        while (i < text.len and text[i] != '"') : (i += 1) {
            if (text[i] == '\\') i += 1;
        }
        return i + 1;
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
    .{ "<", ". . -- b" },     .{ "and", ". . -- ." },  .{ "or", ". . -- ." }, .{ "not", ". -- ." },
    .{ "get", ". . -- ." },   .{ "add", ". . -- ." },  .{ "remove", ". . -- ." },
    .{ "concat", ". . -- ." }, .{ "field", ". . -- ." }, .{ "skip", ". n -- ." },
    .{ "pop", ". -- . ." },   .{ "assoc", ". . . -- ." }, .{ "curry", ". . -- ." },
});

/// words that look at the whole stack or at how they are run
const refused: std.StaticStringMap(void) = .initComptime(.{
    .{"depth"}, .{".s"}, .{"pick"}, .{"spawn"}, .{"time"},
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
    /// the ops `continue :sw` was written for
    jumps: std.ArrayList(usize) = .empty,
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
        if (to.kind == .any) switch (from.kind) {
            .buffer => return s.print("{s}.val", .{expression}),
            .record => {
                const shape = s.w.shapes.items[from.n];
                var fields: std.ArrayList(u8) = .empty;
                for (shape.fields, 0..) |f, i| try fields.print(s.w.a, "{s}, ", .{try s.convert(try s.print("{s}.f{d}", .{ expression, i }), f, .any)});
                return s.print("try rt.record(h, {d}, &.{{ {s}}})", .{ shape.of, fields.items });
            },
            else => {},
        };
        if (from.kind == .any) switch (to.kind) {
            .buffer => return s.print("try rt.buf(h, {s}, {s})", .{ @tagName(to.elem), expression }),
            .record => return s.w.unpack(expression, to.n),
            else => {},
        };
        if (from.kind == .dict or from.kind == .buffer or from.kind == .record or to.kind == .dict or to.kind == .buffer or to.kind == .record)
            return s.w.refuse("{s}: a value of this kind cannot be used that way", .{s.j.word.name});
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
        try s.jumps.append(s.w.a, pc);
        try s.edge(now, pc);
        try s.line("continue :sw {d};", .{pc});
    }

    fn poll(s: *Step) Failed!void {
        try s.line("{s}", .{poll_text});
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
            .push => |v| {
                if (try s.w.valueLooksDown(v)) |found| return s.w.refuse("{s} uses {s}, which is not translated", .{ s.j.word.name, found });
                try s.literal(v);
            },
            .local_get => |i| {
                if (i >= s.locals.len) return s.w.refuse("{s}: a local from outside", .{s.j.word.name});
                const t = s.locals[i] orelse return s.w.refuse("{s}: a local that may not be set", .{s.j.word.name});
                const from = try s.name('l', i, t);
                if (t.kind == .dict) try s.stack.append(a, t) else try s.push(t, "{s}", .{from});
            },
            .local_set => |i| {
                if (i >= s.locals.len) return s.w.refuse("{s}: a local from outside", .{s.j.word.name});
                const x = try s.pop();
                if (x.ty.kind == .dict) {
                    if (x.ty.n != i) return s.w.refuse("{s}: a table of its own is not shared", .{s.j.word.name});
                    s.locals[i] = .{ .kind = .dict, .n = i };
                } else {
                    s.locals[i] = x.ty;
                    try s.line("{s} = {s};", .{ try s.name('l', i, x.ty), x.name });
                }
            },
            .call => |word| {
                if (s.w.vm.kernel.words.get("mark") == word and try s.mapWritten(pc)) return;
                if (s.w.vm.kernel.words.get("iota") == word and try s.sequence(pc)) return;
                if (!s.w.no_dicts and s.w.vm.kernel.words.get("<map>") == word and try s.newDict(pc)) return;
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
                try s.poll();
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
                try s.poll();
                return s.jump(pc + 1 - x.back);
            },
            // leave with an error; `ok` is dropped
            .@"try" => {
                const x = try s.pop();
                if (x.ty.known != null and x.ty.known.? == .@"error") {
                    try s.stack.append(a, x.ty);
                    s.falls = false;
                    return s.jump(s.j.code.ops.len);
                } else if (x.ty.outcome) {
                    try s.stack.append(a, x.ty);
                    try s.jumpIf("rt.isError(h, {s})", .{x.name}, s.j.code.ops.len);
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
            .int => |x| try s.push(.{ .kind = .int, .known = v }, "@as(i64, {d})", .{x}),
            .float => |x| try s.push(.float, "@as(f64, @bitCast(@as(u64, {d})))", .{@as(u64, @bitCast(x))}),
            .boolean => |x| try s.push(.flag, "{}", .{x}),
            .str => |x| try s.push(.text, "\"{f}\"", .{std.zig.fmtString(x)}),
            .map => |m| try s.constantMap(m),
            .rat => |x| try s.push(.ratio, "rt.Rat{{ .num = {d}, .den = {d} }}", .{ x.num, x.den }),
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
        const code = switch (word.impl) {
            .code => |c| c,
            else => return s.outside(word),
        };
        if (try s.fieldOf(code)) return;
        try w.depend(word);
        // how much it takes: what its signature says, or as little as it can do with
        var nin: usize = if (word.sig) |sig| sig.in.len else if (word == s.j.word) s.j.in.len else 0;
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
        for (callee.out.?) |t| if (t.kind == .dict) return w.refuse("{s}: a table of its own cannot be left", .{word.name});
        if (callee != s.j) {
            if (callee.calls_out) |out| s.callsOut(out, false);
            if (callee.slow) |out| s.j.slow = out;
        }
        const base = s.stack.items.len - nin;
        // the last thing a word does to itself is a loop, however long it goes on
        const last = pc + 1 == ops.len or (ops[pc + 1] == .jump and pc + 2 + ops[pc + 1].jump == ops.len);
        if (callee == s.j and base == 0 and last and s.marks.items.len == 0) {
            s.falls = false;
            try s.poll();
            return s.jump(0);
        }
        try s.line("{{", .{});
        var args: std.ArrayList(u8) = .empty;
        for (s.stack.items[base..], callee.in, base..) |t, into, d| {
            try args.print(w.a, ", {s}", .{try s.convert(try s.name('s', d, t), t, into)});
        }
        const one = callee.out.?.len == 1;
        try s.line("    const r = {s}try f{d}(h, depth + 1{s}){s};", .{ if (one) ".{ " else "", number, args.items, if (one) " }" else "" });
        try s.line("    _ = &r;", .{});
        s.stack.shrinkRetainingCapacity(base);
        for (callee.out.?, 0..) |t, i| try s.push(t, "r[{d}]", .{i});
        try s.line("}}", .{});
    }

    /// have the interpreter run `word` on what is on the stack
    fn outside(s: *Step, word: *Word) Failed!void {
        const w = s.w;
        const n = try w.arity(word);
        if (try w.wordLooksDown(word)) |found| return w.refuse("{s} uses {s}, which is not translated", .{ word.name, found });
        var seen: std.AutoHashMapUnmanaged(*const Code, void) = .empty;
        var fails = try w.wordMayFail(word, &seen);
        if (fails and n.out == 0) return w.refuse("{s}: what {s} leaves when it fails is not said", .{ s.j.word.name, word.name });
        if (word.impl != .prim) for (s.stack.items[s.stack.items.len -| n.in ..]) |t| {
            if (t.known) |v| if (v == .quot and try w.mayFail(v.quot.code, &seen)) {
                fails = true;
            };
        };
        var out: std.ArrayList(Ty) = .empty;
        if (fails) {
            // the error, or what it says it leaves
            try out.appendNTimes(w.a, .any, n.out);
        } else if (word.sig != null) {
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
        // a table of the word's own is only read, or changed and put back
        const shuffles = eq(w, "dup") or eq(w, "over") or eq(w, "swap");
        if (shuffles) for (0..@min(2, s.stack.items.len)) |d| {
            if ((try s.peek(d)).kind == .dict) return s.w.refuse("{s}: a table of its own is not shared", .{s.j.word.name});
        };
        if (try s.native(word)) return true;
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
            const t = try s.peek(0);
            if (t.kind == .int) {
                const x = try s.pop();
                try s.push(.int, "~{s}", .{x.name});
                return true;
            }
            if (t.kind != .boolean) return false;
            const x = try s.want(.boolean);
            try s.push(.flag, "!({s})", .{x});
        } else if (eq(w, "and") or eq(w, "or")) {
            // flags, or the bits of whole numbers
            const t = [_]Ty.Tag{ (try s.peek(0)).kind, (try s.peek(1)).kind };
            if (t[0] == .int and t[1] == .int) {
                const y = try s.pop();
                const x = try s.pop();
                try s.push(.int, "{s} {s} {s}", .{ x.name, if (eq(w, "and")) "&" else "|", y.name });
                return true;
            }
            if (t[0] != .boolean and t[1] != .boolean) return false;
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

    /// buffers, fractions, tables of the word's own, and structs being built
    fn native(s: *Step, word: *Word) Failed!bool {
        const a = s.w.a;
        const w = word.name;
        const eq = struct {
            fn f(x: []const u8, y: []const u8) bool {
                return std.mem.eql(u8, x, y);
            }
        }.f;
        const n = s.stack.items.len;
        if (eq(w, "new-buffer")) {
            const k = try s.peek(0);
            const kind = if (k.known) |v| (if (v == .kw) v.kw else null) else null;
            const elem = std.meta.stringToEnum(records.FieldKind, kind orelse return false) orelse return false;
            switch (elem) {
                .i8, .i16, .i32, .i64, .u8, .u16, .u32, .f64 => {},
                else => return false,
            }
            // made by the interpreter, used in place
            const before = s.j.calls_out;
            const slow = s.j.slow;
            try s.invoke(word, 2, &.{.any}, false);
            s.j.calls_out = before;
            s.j.slow = slow;
            const made = try s.pop();
            const t: Ty = .{ .kind = .buffer, .elem = elem, .zname = try s.print("rt.Buf({s})", .{@tagName(elem)}) };
            try s.push(t, "try rt.buf(h, {s}, {s})", .{ @tagName(elem), made.name });
        } else if (eq(w, "set!")) {
            if (n < 3) return false;
            const b = try s.peek(2);
            const item: Ty.Tag = if (b.elem == .f64) .float else .int;
            if (b.kind != .buffer or (try s.peek(1)).kind != .int or (try s.peek(0)).kind != item) return false;
            const x = try s.pop();
            const i = try s.pop();
            const buf = try s.pop();
            if (item == .float) {
                try s.line("{s}.items[try rt.index({s}, {s}.items.len)] = {s};", .{ buf.name, i.name, buf.name, x.name });
            } else try s.line("{s}.items[try rt.index({s}, {s}.items.len)] = try rt.fit({s}, {s});", .{ buf.name, i.name, buf.name, @tagName(b.elem), x.name });
        } else if (eq(w, "get") and n >= 2 and (try s.peek(1)).kind == .buffer) {
            if ((try s.peek(0)).kind != .int) return false;
            const i = try s.pop();
            const buf = try s.pop();
            const item: Ty = if (buf.ty.elem == .f64) .float else .int;
            try s.push(item, "{s}.items[try rt.index({s}, {s}.items.len)]", .{ buf.name, i.name, buf.name });
        } else if (eq(w, "length") and n >= 1 and ((try s.peek(0)).kind == .buffer or (try s.peek(0)).kind == .dict)) {
            const x = try s.pop();
            if (x.ty.kind == .buffer) {
                try s.push(.int, "@as(i64, @intCast({s}.items.len))", .{x.name});
            } else try s.push(.int, "@as(i64, @intCast({s}.count()))", .{try s.name('l', x.ty.n, x.ty)});
        } else if (eq(w, "ratio")) {
            if (n < 2 or (try s.peek(0)).kind != .int or (try s.peek(1)).kind != .int) return false;
            const d = try s.pop();
            const top = try s.pop();
            try s.push(.ratio, "try rt.ratio({s}, {s})", .{ top.name, d.name });
        } else if (eq(w, "get") or eq(w, "has?") or eq(w, "at-or") or eq(w, "assoc")) {
            const deep: usize = if (eq(w, "get") or eq(w, "has?")) 1 else 2;
            if (n <= deep or (try s.peek(deep)).kind != .dict) return false;
            for (0..deep) |d| if ((try s.peek(d)).kind != .int) return s.w.refuse("{s}: a table of its own holds whole numbers", .{s.j.word.name});
            const second: ?Item = if (deep == 2) try s.pop() else null;
            const key = try s.pop();
            const m = try s.pop();
            const table = try s.name('l', m.ty.n, m.ty);
            if (eq(w, "get")) {
                try s.push(.int, "{s}.get({s}) orelse return error.Range", .{ table, key.name });
            } else if (eq(w, "has?")) {
                try s.push(.flag, "{s}.contains({s})", .{ table, key.name });
            } else if (eq(w, "at-or")) {
                try s.push(.int, "{s}.get({s}) orelse {s}", .{ table, key.name, second.?.name });
            } else {
                // it is changed in place, so it has to go back where it was
                const ops = s.j.code.ops;
                if (s.pc + 1 >= ops.len or ops[s.pc + 1] != .local_set or ops[s.pc + 1].local_set != m.ty.n)
                    return s.w.refuse("{s}: a table of its own is not shared", .{s.j.word.name});
                // nothing else may be holding the table as it was
                for (s.stack.items) |t| if (t.kind == .dict and t.n == m.ty.n) return s.w.refuse("{s}: a table of its own is not shared", .{s.j.word.name});
                try s.line("{s}.put(rt.gpa, {s}, {s}) catch return error.Range;", .{ table, key.name, second.?.name });
                var changed = m.ty;
                changed.moved = true;
                try s.stack.append(a, changed);
            }
        } else if (eq(w, "mark>struct")) {
            return s.structure();
        } else return false;
        return true;
    }

    /// `<map> to m`: a table of the word's own
    fn newDict(s: *Step, pc: usize) Failed!bool {
        const ops = s.j.code.ops;
        if (pc + 1 >= ops.len or ops[pc + 1] != .local_set) return false;
        const slot = ops[pc + 1].local_set;
        const t: Ty = .{ .kind = .dict, .n = slot };
        s.locals[slot] = t;
        try s.line("{s}.clearRetainingCapacity();", .{try s.name('l', slot, t)});
        try s.skip(pc + 2);
        return true;
    }

    /// this op took those after it: go on at `to`
    fn skip(s: *Step, to: usize) Failed!void {
        s.after = try s.snapshot();
        try s.next.append(s.w.a, .{ .pc = to, .state = s.after.? });
        s.skips_to = to;
    }

    /// `#P{ ... }`: the fields stay apart, in a Zig struct, until it is needed whole
    fn structure(s: *Step) Failed!bool {
        const a = s.w.a;
        const mark = s.marks.getLastOrNull() orelse return false;
        const count = s.stack.items.len - mark;
        if (count == 0) return false;
        const top = (try s.peek(0)).known orelse return false;
        if (top != .record) return false;
        const t = top.record.type;
        const order = top.record.values;
        const given = count - 1;
        if (t.is_union or given != if (order.len > 0) order.len else t.fields.len) return false;
        // which written value goes in which field, and the defaults of the rest
        const from = try a.alloc(?usize, t.fields.len);
        @memset(from, null);
        for (0..given) |i| from[if (order.len > 0) @intCast(order[i].int) else i] = mark + i;
        const fields = try a.alloc(Ty, t.fields.len);
        for (fields, from, 0..) |*f, at, i| {
            f.* = if (at) |d| s.stack.items[d] else defaulted: {
                const v = t.defaults[i] orelse return false;
                break :defaulted switch (v) {
                    .int => .int,
                    .float => .float,
                    .boolean => .flag,
                    .str => .text,
                    else => return false,
                };
            };
            const fits_it = switch (t.kinds[i]) {
                .num => f.kind == .int or f.kind == .float,
                .i64 => f.kind == .int,
                .f64 => f.kind == .float,
                .bool => f.kind == .boolean,
                .str => f.kind == .str,
                .any => f.kind == .int or f.kind == .float or f.kind == .boolean or f.kind == .str,
                else => false,
            };
            if (!fits_it) return false;
            f.outcome = false;
            f.known = null;
        }
        const of = try s.w.index(&s.w.consts, top);
        const ty = try s.w.shape(t, fields, of);
        var text: std.ArrayList(u8) = .empty;
        for (from, fields, 0..) |at, f, i| {
            if (at) |d| {
                try text.print(a, ".f{d} = {s}, ", .{ i, try s.name('s', d, s.stack.items[d]) });
            } else switch (t.defaults[i].?) {
                .int => |v| try text.print(a, ".f{d} = {d}, ", .{ i, v }),
                .float => |v| try text.print(a, ".f{d} = @as(f64, @bitCast(@as(u64, {d}))), ", .{ i, @as(u64, @bitCast(v)) }),
                .boolean => |v| try text.print(a, ".f{d} = {}, ", .{ i, v }),
                .str => |v| try text.print(a, ".f{d} = \"{f}\", ", .{ i, std.zig.fmtString(v) }),
                else => unreachable,
            }
            _ = f;
        }
        _ = s.marks.pop();
        s.stack.shrinkRetainingCapacity(mark);
        try s.push(ty, "{s}{{ {s}}}", .{ ty.zname, text.items });
        return true;
    }

    /// `.field` of a struct held as its fields
    fn fieldOf(s: *Step, code: *const Code) Failed!bool {
        if (code.ops.len != 2 or code.ops[0] != .push or code.ops[0].push != .kw or code.ops[1] != .call) return false;
        if (s.w.vm.kernel.words.get("field") != code.ops[1].call or s.stack.items.len == 0) return false;
        const t = try s.peek(0);
        if (t.kind != .record) return false;
        const shape = s.w.shapes.items[t.n];
        const i = shape.type.find(code.ops[0].push.kw) orelse return false;
        const x = try s.pop();
        try s.push(shape.fields[i], "{s}.f{d}", .{ x.name, i });
        return true;
    }

    /// a quotation written there, as a function of its own that needs no interpreter
    fn lambda(s: *Step, v: Value, in: []const Ty) Failed!?struct { number: usize, out: Ty } {
        if (v != .quot or v.quot.curried.len != 0) return null;
        // the code calls it by number when it is too deep, so it stays
        const word = try s.w.vm.a.create(Word);
        word.* = .{ .name = quotation_name, .impl = .{ .code = v.quot.code } };
        const before = s.w.jobs.items.len;
        const number = s.w.job(word, v.quot.code, in) catch |e| switch (e) {
            error.Failed, error.Underflow, error.Loosen => return null,
            else => return e,
        };
        const j = s.w.jobs.items[number];
        if (j.calls_out != null or j.out.?.len != 1) {
            s.w.jobs.shrinkRetainingCapacity(before);
            return null;
        }
        return .{ .number = number, .out = j.out.?[0] };
    }

    /// `n iota '(f) map '(p) filter init '(g) fold` as one loop, with no vector made
    fn sequence(s: *Step, pc: usize) Failed!bool {
        const a = s.w.a;
        const kernel = &s.w.vm.kernel.words;
        const ops = s.j.code.ops;
        if (s.stack.items.len == 0 or (try s.peek(0)).kind != .int) return false;
        const count: ?i64 = if ((try s.peek(0)).known) |v| v.int else null;
        var body: std.ArrayList(u8) = .empty;
        var item: Ty = .int;
        var x: []const u8 = "k";
        var filtered = false;
        var made: usize = 0;
        var at = pc + 1;
        while (at + 1 < ops.len and ops[at] == .push and ops[at].push == .quot and ops[at + 1] == .call) : (at += 2) {
            const maps = kernel.get("map") == ops[at + 1].call;
            if (!maps and kernel.get("filter") != ops[at + 1].call) break;
            const f = try s.lambda(ops[at].push, &.{item}) orelse return false;
            if (maps) {
                made += 1;
                const next = try s.print("x{d}", .{made});
                try body.print(a, "                const {s} = try f{d}(h, depth + 1, {s});\n", .{ next, f.number, x });
                x = next;
                item = f.out;
            } else {
                if (f.out.kind != .boolean) return false;
                filtered = true;
                try body.print(a, "                if (!(try f{d}(h, depth + 1, {s}))) continue;\n", .{ f.number, x });
            }
        }
        if (at >= ops.len) return false;
        var acc: Ty = .int;
        var start: []const u8 = "0";
        var step: []const u8 = undefined;
        var end: usize = undefined;
        if (ops[at] == .call and kernel.get("sum") == ops[at].call) {
            // 0, then `+` on each
            switch (item.kind) {
                .int => step = try s.print("try rt.add(acc, {s})", .{x}),
                .float => {
                    // of nothing the sum is the whole 0, so there must be something
                    if (filtered or (count orelse 0) <= 0) return false;
                    acc = .float;
                    step = try s.print("acc + {s}", .{x});
                },
                else => return false,
            }
            end = at + 1;
        } else {
            if (at + 2 >= ops.len or ops[at] != .push or ops[at + 1] != .push or ops[at + 2] != .call or kernel.get("fold") != ops[at + 2].call) return false;
            switch (ops[at].push) {
                .int => |v| start = try s.print("{d}", .{v}),
                .float => |v| {
                    acc = .float;
                    start = try s.print("@as(f64, @bitCast(@as(u64, {d})))", .{@as(u64, @bitCast(v))});
                },
                else => return false,
            }
            const g = try s.lambda(ops[at + 1].push, &.{ acc, item }) orelse return false;
            if (!g.out.eql(acc)) return false;
            step = try s.print("try f{d}(h, depth + 1, acc, {s})", .{ g.number, x });
            end = at + 3;
        }
        const n = try s.pop();
        const result = try s.name('s', s.stack.items.len, acc);
        try s.stack.append(a, acc);
        try s.line("{{", .{});
        try s.line("    var acc: {s} = {s};", .{ acc.zig(), start });
        try s.line("    var k: i64 = 0;", .{});
        try s.line("    while (k < {s}) : (k += 1) {{", .{n.name});
        try s.text.appendSlice(a, body.items);
        try s.line("        acc = {s};", .{step});
        try s.poll();
        try s.line("    }}", .{});
        try s.line("    {s} = acc;", .{result});
        try s.line("}}", .{});
        try s.skip(end);
        return true;
    }

    /// arithmetic and comparison on what is known to be numbers, or strings for `=`
    fn binary(s: *Step, w: []const u8) Failed!bool {
        const y = try s.peek(0);
        const x = try s.peek(1);
        const compares = w[0] == '<' or w[0] == '=';
        // fractions, with each other and with whole numbers
        if ((x.kind == .rat or x.kind == .int) and (y.kind == .rat or y.kind == .int) and (x.kind == .rat or y.kind == .rat)) {
            const b = try s.pop();
            const a = try s.pop();
            const l = try s.print("rt.{s}({s})", .{ if (x.kind == .int) "whole" else "frac", a.name });
            const r = try s.print("rt.{s}({s})", .{ if (y.kind == .int) "whole" else "frac", b.name });
            if (w[0] == '<') {
                try s.push(.flag, "rt.rational.less({s}, {s})", .{ l, r });
            } else if (w[0] == '=') {
                try s.push(.flag, "rt.requal({s}, {s})", .{ l, r });
            } else {
                const op: []const u8 = switch (w[0]) {
                    '+' => "radd",
                    '-' => "rsub",
                    '*' => "rmul",
                    else => "rdiv",
                };
                try s.push(.ratio, "try rt.{s}({s}, {s})", .{ op, l, r });
            }
            return true;
        }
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
        // the whole number first
        if (compares and x.kind != y.kind) {
            const f: []const u8 = if (w[0] == '=') "same" else if (x.kind == .int) "less" else "more";
            const i, const d = if (x.kind == .int) .{ a.name, b.name } else .{ b.name, a.name };
            try s.push(.flag, "rt.{s}({s}, {s})", .{ f, i, d });
            return true;
        }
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
        .rat => "rt.part",
    };
}
fn opener(k: Kind) []const u8 {
    return switch (k) {
        .str => "rt.text",
        .map => "rt.map",
        .rat => "rt.unpart",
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
        .rat => .rat,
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
        .rat => .{ .rat = rt.unpart(x) },
    };
}

fn toSlot(v: Value, k: Kind) ?Slot {
    return switch (k) {
        .int => if (v == .int) .{ .int = v.int } else null,
        .float => if (v == .float) .{ .float = v.float } else null,
        .boolean => if (v == .boolean) .{ .int = @intFromBool(v.boolean) } else null,
        .str => if (v == .str) .{ .ptr = @constCast(v.str.ptr), .len = v.str.len } else null,
        .map => if (v == .map) .{ .ptr = @ptrCast(@constCast(v.map)) } else null,
        .rat => if (v == .rat) rt.part(v.rat) else null,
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
fn hBuffer(ctx: *anyopaque, x: *const rt.Val, out: *Slot) callconv(.c) u32 {
    const v = valueOf(x);
    if (v != .buffer) return Ctx.of(ctx).stop(error.TypeMismatch);
    out.* = .{ .ptr = v.buffer.items().ptr, .len = v.buffer.len };
    return 0;
}
fn hRecord(ctx: *anyopaque, n: u32, fields: [*]const rt.Val, count: u32, out: *rt.Val) callconv(.c) u32 {
    const c = Ctx.of(ctx);
    const a = making(ctx).a;
    const t = valueOf(&c.gear.consts[n]).record.type;
    const values = a.alloc(Value, count) catch return c.stop(error.OutOfMemory);
    for (values, fields[0..count]) |*v, *f| v.* = valueOf(f);
    const r = a.create(records.Record) catch return c.stop(error.OutOfMemory);
    r.* = .{ .type = t, .values = values };
    out.* = valOf(.{ .record = r });
    return 0;
}
fn hField(ctx: *anyopaque, x: *const rt.Val, n: u32, of: u32, out: *rt.Val) callconv(.c) u32 {
    const c = Ctx.of(ctx);
    const v = valueOf(x);
    // a word can leave something else than it says
    if (v != .record or v.record.type != valueOf(&c.gear.consts[of]).record.type) return c.stop(error.TypeMismatch);
    out.* = valOf(v.record.values[n]);
    return 0;
}
fn hConcat(ctx: *anyopaque, x: *const Slot, y: *const Slot, out: *Slot) align(64) callconv(.c) u32 {
    const r = strings.concat(making(ctx), rt.text(x.*), rt.text(y.*)) catch return Ctx.of(ctx).stop(error.OutOfMemory);
    out.* = rt.str(r);
    return 0;
}
fn hUpper(ctx: *anyopaque, x: *const Slot, out: *Slot) callconv(.c) u32 {
    const r = std.ascii.allocUpperString(making(ctx).a, rt.text(x.*)) catch return Ctx.of(ctx).stop(error.OutOfMemory);
    out.* = rt.str(r);
    return 0;
}
fn hToStr(ctx: *anyopaque, x: i64, out: *Slot) align(64) callconv(.c) u32 {
    const r = strings.of(making(ctx), .{ .int = x }) catch return Ctx.of(ctx).stop(error.OutOfMemory);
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
fn hLook(ctx: *anyopaque) callconv(.c) void {
    const vm = Ctx.of(ctx).vm;
    if (prims.nowNs() >= vm.slice_end) tasks.turn(vm);
}
fn hLen(m: *const anyopaque) callconv(.c) i64 {
    return @intCast(mapOf(m).count);
}

/// what a value the word takes must be for the code to take it
fn fits(g: *const Gear, v: Value, t: Ty) bool {
    if (t.kind == .any) return true;
    if (t.kind == .record) {
        const s = g.shapes[t.n];
        if (v != .record or v.record.type != s.type) return false;
        for (v.record.values, s.fields) |x, f| if (kindOf(x) != f.scalar()) return false;
        return true;
    }
    if (toSlot(v, t.scalar()) == null) return false;
    if (t.kind != .map) return true;
    // the map knows what was ever put in it, so nothing need be gone through
    return v.map.marks & ~(markOf(t.k) | markOf(t.v) << 8) == 0;
}

/// the mark of a key or value of this kind, as vm.KeyContext gives it
fn markOf(k: Kind) u16 {
    return switch (k) {
        .int => 1,
        .float => 2,
        .boolean => 4,
        .str => 8,
        .rat => 16,
        .map => 32,
    };
}

/// the kind there is one mark for, if it may be in a map as itself
fn kindOfMark(m: u16) ?Kind {
    return for ([_]Kind{ .int, .float, .boolean, .str, .rat }) |k| {
        if (m == markOf(k)) break k;
    } else null;
}

pub fn entryOf(g: *const Gear) ?Entry_ {
    return g.entry.load(.acquire) orelse (if (g.later) |l| l.load(.acquire) else null);
}

/// is `g` the translation of what `w` is now, built and not found slower, for some kinds
/// at least?
pub fn ready(w: *const Word, g: *const Gear) bool {
    if (w.impl != .code or w.impl.code != g.code) return false;
    var at: ?*const Gear = g;
    while (at) |x| : (at = x.next) if (entryOf(x) != null and !x.rejected()) return true;
    return false;
}

/// is `w` translated as it is now, whether or not that is built?
pub fn current(w: *const Word) bool {
    const g = w.gear orelse return false;
    if (w.impl != .code or w.impl.code != g.code) return false;
    for (g.deps) |d| if (!std.meta.eql(d.word.impl, d.impl)) return false;
    return true;
}

/// Is `w` translated for what is on top of `given`, whatever came of it?
pub fn has(w: *const Word, given: []const Value) bool {
    if (!current(w)) return false;
    var at = w.gear;
    next: while (at) |g| : (at = g.next) {
        if (given.len < g.in.len) continue;
        for (g.in, given[given.len - g.in.len ..]) |t, v| if (!fits(g, v, t)) continue :next;
        return true;
    }
    return false;
}

/// The trial of the translation `run` would run now, while it is still open.
pub fn openTrial(vm: *Vm, w: *const Word) ?*Trial {
    if (vm.gear_depth >= max_depth or vm.watch != null or vm_mod.coverage.enabled) return null;
    var at = w.gear;
    next: while (at) |g| : (at = g.next) {
        if (w.impl.code != g.code) return null;
        if (g.rejected() or entryOf(g) == null or vm.stack.items.len < g.in.len) continue;
        for (g.deps) |d| if (!std.meta.eql(d.word.impl, d.impl)) continue :next;
        for (g.in, vm.stack.items[vm.stack.items.len - g.in.len ..]) |t, v| if (!fits(g, v, t)) continue :next;
        const t = g.trial orelse return null;
        return if (t.verdict == .open) t else null;
    }
    return null;
}

/// Run `w` as the Zig it was translated into: `no`, with nothing done, if that cannot be.
/// In a task it gets a stack of its own, and `stopped` is for `proceed` to go on with.
pub noinline fn run(vm: *Vm, w: *Word, first: *const Gear) Error!jit.Ran {
    var g = first;
    while (true) {
        const ran = try runOne(vm, w, g);
        if (ran != .no) return ran;
        g = g.next orelse return .no;
    }
}

inline fn runOne(vm: *Vm, w: *Word, g: *const Gear) Error!jit.Ran {
    if (w.impl.code != g.code) return .no;
    // not built yet, or watched, or deep already: run the word as it was
    const entry = entryOf(g) orelse return .no;
    if (g.rejected()) return .no;
    if (vm.gear_depth >= max_depth or vm.watch != null or vm_mod.coverage.enabled) return .no;
    // a word written into the code and since redefined: the code is out of date
    for (g.deps) |d| if (!std.meta.eql(d.word.impl, d.impl)) return .no;
    if (vm.stack.items.len < g.in.len) return .no;
    const base = vm.stack.items.len - g.in.len;
    var args: [abi.max_params]rt.Val = undefined;
    for (args[0..g.in.len], g.in, vm.stack.items[base..]) |*x, t, v| {
        if (!fits(g, v, t)) return .no;
        // the code takes a typed value apart itself
        x.* = valOf(v);
    }

    if (vm.running != null) if (try inTask(vm, w, g)) |ran| return ran;
    try enter(vm, g, entry, &args);
    return .done;
}

/// Start it on a stack of its own: null if it needs none, or there is none to have.
noinline fn inTask(vm: *Vm, w: *Word, g: *const Gear) Error!?jit.Ran {
    if (!jit.supported or vm.fiber != null or vm.floor != 0 or !g.stops) return null;
    if (vm.frames.capacity - vm.frames.items.len <= 2) return null;
    const f = fibers.take(vm) orelse return null;
    f.gear = g;
    f.word = w;
    f.vm = vm;
    f.run = &onFiber;
    f.prepare();
    vm.running.?.fiber = f;
    return try proceed(vm);
}

fn onFiber(f: *fibers.Fiber) void {
    const vm = f.vm;
    const g: *const Gear = @ptrCast(@alignCast(f.gear.?));
    // what it calls in the interpreter runs down to its own frames, and not the task's
    vm.floor = 1;
    vm.gear_depth = 0;
    f.failed = null;
    var args: [abi.max_params]rt.Val = undefined;
    for (args[0..g.in.len], vm.stack.items[vm.stack.items.len - g.in.len ..]) |*x, v| x.* = valOf(v);
    enter(vm, g, entryOf(g).?, &args) catch |e| {
        f.failed = e;
    };
}

/// Go on with the translated word the running task is in.
pub fn proceed(vm: *Vm) Error!jit.Ran {
    const f = vm.running.?.fiber.?;
    if (!f.go(vm)) return .stopped;
    vm.running.?.fiber = null;
    f.busy = false;
    f.gear = null;
    return if (f.failed) |e| e else .done;
}

/// Run the code on `args`, which are what is on the stack.
inline fn enter(vm: *Vm, g: *const Gear, entry: Entry_, args: *[abi.max_params]rt.Val) Error!void {
    const base = vm.stack.items.len - g.in.len;
    // taken: a word called from the code does not find them. `args` keeps them alive
    vm.stack.shrinkRetainingCapacity(base);
    var out: [abi.max_results]rt.Val = undefined;
    var ctx: Ctx = .{ .vm = vm, .gear = g };
    var host: rt.Host = .{
        .ctx = &ctx,
        .consts = g.consts.ptr,
        .box = hBox,
        .unbox = hUnbox,
        .call = hCall,
        .outcome = hOutcome,
        .match = hMatch,
        .buffer = hBuffer,
        .record = hRecord,
        .field = hField,
        .concat = hConcat,
        .upper = hUpper,
        .to_str = hToStr,
        .map_get = hGet,
        .map_has = hHas,
        .map_put = hPut,
        .map_len = hLen,
        .task = vm.fiber != null,
        .look = hLook,
    };
    errdefer vm.stack.shrinkRetainingCapacity(@min(base, vm.stack.items.len));
    switch (entry(&host, args, &out, vm.gear_depth)) {
        0 => {},
        2 => return error.OutOfRange,
        3 => return error.DivideByZero,
        4 => return error.TypeMismatch,
        else => return ctx.failed orelse error.Failed,
    }
    vm.stack.shrinkRetainingCapacity(base);
    for (out[0..g.out.len]) |*x| try vm.push(valueOf(x));
}

/// The translation of `from` for `to`, its copy in a new thread: the same code, with
/// words, types and values of the thread's own. `c` is threads.zig's copier.
pub fn copy(c: anytype, from: *const Word, to: *Word) Error!?*const Gear {
    return copyOne(c, from.gear.?, from, to);
}

fn copyOne(c: anytype, g: *const Gear, from: *const Word, to: *Word) Error!?*const Gear {
    if (from.impl != .code or from.impl.code != g.code or to.impl != .code) return null;
    for (g.deps) |d| if (!std.meta.eql(d.word.impl, d.impl)) return null;
    const a = c.a;
    const deps = try a.alloc(Dep, g.deps.len);
    for (deps, g.deps) |*d, x| {
        const word = try c.word(x.word);
        d.* = .{ .word = word, .impl = word.impl };
    }
    const consts = try a.alloc(rt.Val, g.consts.len);
    for (consts, g.consts) |*x, *y| x.* = valOf(try c.value(valueOf(y)));
    const calls = try a.alloc(*Word, g.calls.len);
    for (calls, g.calls) |*x, y| x.* = if (y.name.ptr == quotation_name.ptr) made: {
        // no word of a vocabulary's
        const written = try a.create(vm_mod.Closure);
        written.* = .{ .code = y.impl.code, .curried = &.{} };
        const q = (try c.value(.{ .quot = written })).quot;
        const word = try a.create(Word);
        word.* = .{ .name = quotation_name, .impl = .{ .code = q.code } };
        break :made word;
    } else try c.word(y);
    const matches = try a.alloc(*const vm_mod.Match, g.matches.len);
    for (matches, g.matches) |*x, y| x.* = try c.match(y);
    const shapes = try a.alloc(Shape, g.shapes.len);
    for (shapes, g.shapes) |*x, y| x.* = .{ .type = try c.recordType(y.type), .fields = try a.dupe(Ty, y.fields), .of = y.of };
    const out = try a.create(Gear);
    out.* = .{
        .code = to.impl.code,
        .entry = .init(g.entry.load(.acquire)),
        .later = g.later,
        .in = try a.dupe(Ty, g.in),
        .out = try a.dupe(Ty, g.out),
        .deps = deps,
        .consts = consts,
        .calls = calls,
        .matches = matches,
        .shapes = shapes,
        .source = try a.dupe(u8, g.source),
        .stops = g.stops,
        .next = if (g.next) |x| try copyOne(c, x, from, to) else null,
    };
    if (g.trial) |t| {
        out.trial = try a.create(Trial);
        out.trial.?.* = t.*;
    }
    return out;
}

// ---------------------------------------------------------------- building --

/// The library for `source`: its path, and how to make it if it is not there.
const Build = struct {
    lib: [:0]const u8,
    source: []const u8,
    argv: []const []const u8,
    /// a folder of this build's own: another may be making the same code
    own: []const u8,
    part: [:0]const u8,

    fn done(b: *const Build, io: Io) bool {
        Io.Dir.cwd().access(io, b.lib, .{}) catch return false;
        return true;
    }

    /// Run zig. Uses no more of the VM than `io`, so it may be on a thread of its own.
    fn run(b: *const Build, a: std.mem.Allocator, io: Io) !void {
        const dir = Io.Dir.cwd();
        b.clear(a, io) catch {};
        try dir.createDirPath(io, b.own);
        for ([_][2][]const u8{ .{ "gear.zig", b.source }, .{ "rt.zig", rt_src }, .{ "abi.zig", abi_src }, .{ "rational.zig", rational_src } }) |f| {
            try dir.writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ b.own, f[0] }), .data = f[1] });
        }
        const r = try std.process.run(a, io, .{ .argv = b.argv });
        if (r.term != .exited or r.term.exited != 0) {
            std.debug.print("{s}", .{r.stderr});
            return error.ZigFailed;
        }
        if (std.c.rename(b.part.ptr, b.lib.ptr) != 0) return error.CannotWrite;
        dir.deleteTree(io, b.own) catch {};
    }

    /// Take away what programs that ended during this same build left of it.
    fn clear(b: *const Build, a: std.mem.Allocator, io: Io) !void {
        const folder = std.fs.path.dirname(b.own).?;
        var dir = try Io.Dir.cwd().openDir(io, folder, .{ .iterate = true });
        defer dir.close(io);
        var gone: std.ArrayList([]const u8) = .empty;
        var it = dir.iterate();
        while (try it.next(io)) |e| {
            if (e.kind != .directory) continue;
            const dash = std.mem.indexOfScalar(u8, e.name, '-') orelse continue;
            const pid = std.fmt.parseInt(std.c.pid_t, e.name[0..dash], 10) catch continue;
            if (pid <= 0 or std.c.kill(pid, @enumFromInt(0)) == 0 or std.c.errno(-1) != .SRCH) continue;
            try gone.append(a, try a.dupe(u8, e.name));
        }
        for (gone.items) |name| dir.deleteTree(io, name) catch {};
    }

    fn load(path: [:0]const u8) ?Entry_ {
        const handle = std.c.dlopen(path.ptr, .{ .NOW = true }) orelse return null;
        return @ptrCast(@alignCast(std.c.dlsym(handle, "gear_entry") orelse return null));
    }

    /// what a built program carries the library for `source` under
    fn key(a: std.mem.Allocator, source: []const u8) Error![]const u8 {
        var h = std.crypto.hash.sha2.Sha256.init(.{});
        for ([_][]const u8{ source, rt_src, abi_src, rational_src }) |part| h.update(part);
        return std.fmt.allocPrint(a, "#gear-{s}", .{std.fmt.bytesToHex(h.finalResult()[0..16].*, .lower)});
    }

    fn of(w: *Writer, a: std.mem.Allocator, source: []const u8) Error!Build {
        const zig: []const u8 = if (std.c.getenv("PASTICHE_ZIG")) |z| std.mem.span(z) else "zig";
        var h = std.crypto.hash.sha2.Sha256.init(.{});
        for ([_][]const u8{ source, rt_src, abi_src, rational_src }) |part| h.update(part);
        h.update(zig);
        const hex = std.fmt.bytesToHex(h.finalResult()[0..16].*, .lower);
        const folder = try std.fs.path.join(a, &.{ try native.cacheFolder(w.vm), &hex });
        const lib = try std.fs.path.joinZ(a, &.{ folder, "gear.so" });
        const own = try std.fmt.allocPrint(a, "{s}/{d}-{d}", .{ folder, std.c.getpid(), builds.fetchAdd(1, .monotonic) });
        const part = try std.fs.path.joinZ(a, &.{ own, "gear.so" });
        const argv = try a.dupe([]const u8, &.{
            try a.dupe(u8, zig),
            "build-lib",
            "-dynamic",
            "-OReleaseSafe",
            "-fstrip",
            "-lc",
            "--dep",
            "rt",
            try std.mem.concat(a, u8, &.{ "-Mroot=", own, "/gear.zig" }),
            "--dep",
            "abi",
            try std.mem.concat(a, u8, &.{ "-Mrt=", own, "/rt.zig" }),
            try std.mem.concat(a, u8, &.{ "-Mabi=", own, "/abi.zig" }),
            "--name",
            "gear",
            try std.mem.concat(a, u8, &.{ "-femit-bin=", part }),
        });
        return .{ .lib = lib, .source = try a.dupe(u8, source), .argv = argv, .own = own, .part = part };
    }
};

/// how many builds this program began
var builds: std.atomic.Value(u32) = .init(0);
/// builds still going on, for `zig-wait`
var pending: std.atomic.Value(u32) = .init(0);
/// a build that `auto-zig` began is going on: it does one at a time
pub var busy: std.atomic.Value(bool) = .init(false);
/// there is no Zig here, so there is nothing to look for
pub var no_zig: std.atomic.Value(bool) = .init(false);

/// What a build in the background holds: nothing of the VM's, which may be gone first.
const Later = struct {
    arena: std.heap.ArenaAllocator,
    build: Build,
    /// the word it is for
    name: []const u8,
    io: Io,
    /// where the code goes when it is there
    entry: *std.atomic.Value(?Entry_),
    auto: bool,

    fn run(l: *Later) void {
        // what nobody asked for gives way to all else. `l` is in the arena, which goes
        const unasked = l.auto;
        if (unasked and builtin.os.tag == .linux) _ = std.os.linux.syscall3(.setpriority, 0, 0, 19);
        defer {
            var arena = l.arena;
            arena.deinit();
            _ = pending.fetchSub(1, .release);
            if (unasked) busy.store(false, .release);
        }
        l.build.run(l.arena.allocator(), l.io) catch |e| {
            if (l.auto) return no_zig.store(e == error.FileNotFound or no_zig.load(.monotonic), .monotonic);
            std.debug.print("zig-later: {s}: {s}; the word stays as it is\n", .{ l.name, @errorName(e) });
            return;
        };
        if (Build.load(l.build.lib)) |f| l.entry.store(f, .release);
    }
};

/// the whole source: the functions, and the one the host calls
fn whole(w: *Writer, root: usize) Error![]const u8 {
    const j = w.jobs.items[root];
    var src: std.ArrayList(u8) = .empty;
    try src.appendSlice(w.a, "const std = @import(\"std\");\nconst rt = @import(\"rt\");\npub const panic = rt.panic;\n");
    // written once, and compiled with and without looking at the clock
    try src.appendSlice(w.a, "\nfn Written(comptime in_task: bool) type {\n    return struct {\nconst polls = in_task;\n");
    for (w.shapes.items, 0..) |shape, i| {
        try src.print(w.a, "\nconst S{d} = struct {{ ", .{i});
        for (shape.fields, 0..) |f, k| try src.print(w.a, "f{d}: {s}, ", .{ k, f.zig() });
        try src.appendSlice(w.a, "};\n");
    }
    for (w.jobs.items) |x| try src.appendSlice(w.a, x.text);
    try src.appendSlice(w.a, "\npub fn run(h: *rt.Host, args: [*]const rt.Val, out: [*]rt.Val, depth: u32) rt.Fail!void {\n    _ = &h;\n    _ = &args;\n    _ = &out;\n    _ = &std;\n");
    const one = j.out.?.len == 1;
    try src.print(w.a, "    const r = {s}f{d}(h, depth", .{ if (one) ".{ " else "", root });
    for (j.in, 0..) |t, i| {
        if (t.kind == .record) {
            try src.print(w.a, ", {s}", .{try w.unpack(try std.fmt.allocPrint(w.a, "args[{d}]", .{i}), t.n)});
        } else if (t.kind == .any) {
            try src.print(w.a, ", args[{d}]", .{i});
        } else {
            const k = t.scalar();
            try src.print(w.a, ", {s}((try rt.unbox(h, args[{d}], .{s}))){s}", .{ opener(k), i, @tagName(k), closer(k) });
        }
    }
    try src.appendSlice(w.a, if (one) ") };\n" else ");\n");
    try src.appendSlice(w.a, "    _ = &r;\n    if (h.failed != 0) return;\n");
    for (j.out.?, 0..) |t, i| {
        if (t.kind == .record) {
            const s = w.shapes.items[t.n];
            try src.print(w.a, "    out[{d}] = try rt.record(h, {d}, &.{{ ", .{ i, s.of });
            for (s.fields, 0..) |f, k| {
                const kind = f.scalar();
                try src.print(w.a, "try rt.box(h, .{s}, {s}(r[{d}].f{d})), ", .{ @tagName(kind), boxer(kind), i, k });
            }
            try src.appendSlice(w.a, "});\n");
        } else if (t.kind == .any) {
            try src.print(w.a, "    out[{d}] = r[{d}];\n", .{ i, i });
        } else if (t.kind == .buffer) {
            try src.print(w.a, "    out[{d}] = r[{d}].val;\n", .{ i, i });
        } else {
            const k = t.scalar();
            try src.print(w.a, "    out[{d}] = try rt.box(h, .{s}, {s}(r[{d}]));\n", .{ i, @tagName(k), boxer(k), i });
        }
    }
    const polled = std.mem.indexOf(u8, src.items, poll_text) != null;
    try src.appendSlice(w.a, "}\n    };\n}\n");
    const head = "(h: *rt.Host, args: [*]const rt.Val, out: [*]rt.Val, depth: u32) callconv(.c) u32 {\n";
    // the copy for tasks out of the way, so that the other needs no room for it
    if (polled) try src.appendSlice(w.a, "\nnoinline fn inTask" ++ head ++ "    Written(true).run(h, args, out, depth) catch |e| return rt.code(e);\n    return h.failed;\n}\n");
    try src.appendSlice(w.a, "\nexport fn gear_entry" ++ head);
    if (polled) try src.appendSlice(w.a, "    if (h.task) {\n        @branchHint(.unlikely);\n        return inTask(h, args, out, depth);\n    }\n");
    try src.appendSlice(w.a, "    Written(false).run(h, args, out, depth) catch |e| return rt.code(e);\n    return h.failed;\n}\n");
    return src.items;
}

/// `auto`: behind, one at a time, and with nothing said when it comes to nothing
const How = enum { now, anyway, later, auto };

fn translate(vm: *Vm, how: How) Error!void {
    const name = try vm.nextWordToken();
    const word = vm.lookup(name) orelse {
        vm.err_token = name;
        return error.UnknownWord;
    };
    if (vm.data_only) {
        vm.err_token = "to-zig: not in a file that only describes";
        return error.Failed;
    }
    // only being read, for an editor: there is nothing to run faster
    if (vm.dry) return;
    try translateWord(vm, name, word, how, null);
}

/// how many translations a word may have, each for other kinds of values
const max_kinds = 4;

/// `given`: the top of the stack where the word was called, which says what it takes;
/// null to go by its signature.
pub fn translateWord(vm: *Vm, name: []const u8, word: *Word, how: How, given: ?[]const Value) Error!void {
    const later = how == .later or how == .auto;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var w: Writer = .{ .vm = vm, .a = arena.allocator(), .root = word };
    const code = switch (word.impl) {
        .code => |c| c,
        else => return w.refuse("{s} is not a word defined with `:`", .{name}),
    };
    if (vm.kernel.words.get(word.name) == word) return w.refuse("{s} is the library's", .{name});
    if (how != .auto and word.gear != null and word.gear.?.code == code) return;
    const takes = (w.arity(word) catch return w.refuse("{s}: what it takes is not known", .{name})).in;
    if (given) |x| if (x.len < takes) return;
    var others: usize = 0;
    if (how == .auto and current(word)) {
        if (has(word, given.?)) return;
        var at = word.gear;
        while (at) |g| : (at = g.next) others += 1;
        if (others >= max_kinds) return;
    }
    var in = try w.taken(word, given);
    if (in.len > abi.max_params) return w.refuse("{s} takes too much", .{name});
    const root = w.job(word, code, in) catch |first| again: {
        if (first != error.Failed) break :again @as(Failed!usize, first);
        w = .{ .vm = vm, .a = arena.allocator(), .root = word, .no_dicts = true };
        // the shapes of structs are numbered anew
        in = try w.taken(word, given);
        break :again w.job(word, code, in);
    } catch |e| switch (e) {
        error.Underflow => return w.refuse("{s} takes more than it says", .{name}),
        error.Loosen => return w.refuse("{s} does not leave what it says", .{name}),
        else => |x| return x,
    };
    if (w.jobs.items[root].slow) |calls| if (how != .anyway) {
        if (how == .auto) return;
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
    // a program built with `pastiche build` carries the code, and has no Zig to make it
    const carried: ?Entry_ = if (vm.bundle) |bundle|
        Build.load(try native.inMemory(vm, name, bundle.get(try Build.key(w.a, source)) orelse return held.deinit())) orelse return held.deinit()
    else
        null;
    const b = if (carried == null) try Build.of(&w, held.allocator(), source) else undefined;

    const consts = try vm.a.alloc(rt.Val, w.consts.items.len);
    for (consts, w.consts.items) |*x, v| x.* = valOf(v);
    // the arena the field types were written in goes
    for (w.shapes.items) |*s| s.fields = try vm.a.dupe(Ty, s.fields);
    const g = try vm.a.create(Gear);
    g.* = .{
        .in = try vm.a.dupe(Ty, in),
        .out = try vm.a.dupe(Ty, out),
        .code = code,
        .deps = try vm.a.dupe(Dep, w.deps.items),
        .consts = consts,
        .calls = try vm.a.dupe(*Word, w.calls.items),
        .matches = try vm.a.dupe(*const vm_mod.Match, w.matches.items),
        .shapes = try vm.a.dupe(Shape, w.shapes.items),
        .source = try vm.a.dupe(u8, source),
        .stops = std.mem.indexOf(u8, source, poll_text) != null or for (w.jobs.items) |j| {
            if (j.calls_out != null or j.recursed) break true;
        } else false,
        .next = if (others > 0) word.gear else null,
    };
    if (how == .auto) {
        g.trial = try vm.a.create(Trial);
        g.trial.?.* = .{};
    }
    // what only the types of a value said is not kept
    for (@constCast(g.in)) |*t| t.known = null;
    for (@constCast(g.out)) |*t| t.known = null;

    // built in the background, the word runs as it was until the code is there
    var thread = false;
    if (carried == null and !b.done(io)) {
        // a program being built needs the code there and then
        if (later and vm.found == null) {
            // never freed: the thread may outlive the VM
            const cell = try gpa.create(std.atomic.Value(?Entry_));
            cell.* = .init(null);
            const l = try held.allocator().create(Later);
            const its_name = try held.allocator().dupe(u8, name);
            // and it keeps to one core
            var build = b;
            if (how == .auto) build.argv = try std.mem.concat(held.allocator(), []const u8, &.{ b.argv, &.{"-j1"} });
            l.* = .{ .arena = held, .build = build, .name = its_name, .io = io, .entry = cell, .auto = how == .auto };
            _ = pending.fetchAdd(1, .acquire);
            if (how == .auto) busy.store(true, .release);
            const t = std.Thread.spawn(.{}, Later.run, .{l}) catch {
                _ = pending.fetchSub(1, .release);
                if (how == .auto) busy.store(false, .release);
                return w.refuse("cannot start a thread", .{});
            };
            t.detach();
            g.later = cell;
            thread = true;
        } else b.run(held.allocator(), io) catch |e| return w.refuse("zig could not build the translation in {s}: {s} (set PASTICHE_ZIG)", .{ b.own, @errorName(e) });
    }
    if (!thread) {
        g.entry.store(carried orelse Build.load(b.lib) orelse return w.refuse("cannot open {s}", .{b.lib}), .release);
        if (vm.found) |found| {
            const bytes = Io.Dir.cwd().readFileAlloc(io, b.lib, found.a, .limited(64 << 20)) catch return w.refuse("cannot read {s}", .{b.lib});
            try found.files.put(found.a, try Build.key(found.a, source), bytes);
        }
        held.deinit();
    }

    word.gear = g;
}

/// `to-zig: name`
fn toZig(vm: *Vm) Error!void {
    try translate(vm, .now);
}

/// `to-zig!: name` translates even what will be slower
fn toZigAnyway(vm: *Vm) Error!void {
    try translate(vm, .anyway);
}

/// `zig-later: name`
fn zigLater(vm: *Vm) Error!void {
    try translate(vm, .later);
}

/// ( -- )  wait for what `zig-later:` is building
fn zigWait(vm: *Vm) Error!void {
    const io = vm.io orelse return;
    while (pending.load(.acquire) > 0) io.sleep(.fromMilliseconds(5), .awake) catch return;
}

/// `see-zig: name` prints what `to-zig:` wrote
fn seeZig(vm: *Vm) Error!void {
    const name = try vm.nextWordToken();
    if (vm.lookup(name)) |word| if (word.gear) |g| if (word.impl == .code and word.impl.code == g.code) {
        try vm.out.writeAll(g.source);
        return;
    };
    vm.err_token = try std.fmt.allocPrint(vm.a, "{s} has not been translated", .{name});
    return error.Failed;
}

pub const Entry = struct { []const u8, *const fn (*Vm) Error!void };
pub const words = [_]Entry{ .{ "zig-wait", zigWait } };
pub const immediates = [_]Entry{ .{ "to-zig:", toZig }, .{ "to-zig!:", toZigAnyway }, .{ "zig-later:", zigLater }, .{ "see-zig:", seeZig } };
