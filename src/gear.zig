//! The second gear, a trial: `to-zig: name` writes a word, and the words it calls, as Zig
//! functions, builds them, and lets the word run as that. The stack is gone: each place on
//! it is a variable. What the code cannot finish (an overflow, a key that is not there)
//! it leaves to the interpreter, which runs the word again from the start; no translated
//! word has an effect, so that says the same as if it had never been translated.
const std = @import("std");
const Io = std.Io;
const vm_mod = @import("vm.zig");
const Vm = vm_mod.Vm;
const Value = vm_mod.Value;
const Word = vm_mod.Word;
const Code = vm_mod.Code;
const Map = vm_mod.Map;
const Error = vm_mod.Error;
const native = @import("native.zig");
const abi = @import("abi");
const rt = @import("gear_rt.zig");
const Slot = abi.Slot;
const Kind = rt.Kind;

const rt_src = @embedFile("gear_rt.zig");
const abi_src = @embedFile("native_abi.zig");
const gpa = std.heap.page_allocator;

/// the type of a value: for a map, of its keys and values too
const Ty = struct {
    kind: Kind,
    k: Kind = .int,
    v: Kind = .int,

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
        };
    }
    /// a tag that keeps variables of different types apart
    fn tag(t: Ty, a: std.mem.Allocator) Error![]const u8 {
        const letters = "ifbsm";
        if (t.kind != .map) return letters[@intFromEnum(t.kind)..][0..1];
        return std.fmt.allocPrint(a, "m{c}{c}", .{ letters[@intFromEnum(t.k)], letters[@intFromEnum(t.v)] });
    }
};

const Gear = struct {
    entry: *const fn (*const rt.Host, [*]const Slot, [*]Slot) callconv(.c) u32,
    in: []const Ty,
    out: []const Ty,
    /// the word as it was, for what the Zig code leaves to the interpreter
    plain: *Word,
    /// the words written into the code, as they were then
    deps: []const Dep,
    /// the maps the code holds the addresses of
    maps: []const *const Map,
    source: []const u8,
};
const Dep = struct { word: *const Word, impl: @FieldType(Word, "impl") };

/// one function to write: a body, for arguments of these types
const Job = struct {
    word: *const Word,
    code: *const Code,
    in: []const Ty,
    out: ?[]const Ty = null,
    text: []const u8 = "",
};

const Failed = Error || error{Underflow};

/// what is on the stack and in the locals before an op
const State = struct {
    stack: []const Ty,
    locals: []const ?Ty,
};

const Writer = struct {
    vm: *Vm,
    a: std.mem.Allocator,
    /// the word being translated: what it says of itself changes with it
    root: *const Word,
    jobs: std.ArrayList(*Job) = .empty,
    deps: std.ArrayList(Dep) = .empty,
    /// maps built for the code; the collector sees them here, on the VM's heap
    maps: std.ArrayList(*const Map) = .empty,
    /// the map of each `{` in a body
    literals: std.AutoHashMapUnmanaged(*const vm_mod.Op, *const Map) = .empty,

    fn refuse(w: *Writer, comptime why: []const u8, args: anytype) Error {
        w.vm.err_token = std.fmt.allocPrint(w.vm.a, "to-zig: " ++ why, args) catch return error.OutOfMemory;
        return error.Failed;
    }

    /// the function for `word` given these arguments, written once
    fn job(w: *Writer, word: *const Word, code: *const Code, in: []const Ty) Failed!usize {
        next: for (w.jobs.items, 0..) |j, i| {
            if (j.code != code or j.in.len != in.len) continue;
            for (j.in, in) |x, y| if (!x.eql(y)) continue :next;
            // a word that calls itself is only known by what it says it leaves
            if (j.out == null) j.out = try w.declared(word, false);
            return i;
        }
        const j = try w.a.create(Job);
        j.* = .{ .word = word, .code = code, .in = in };
        const index = w.jobs.items.len;
        try w.jobs.append(w.a, j);
        errdefer _ = w.jobs.pop();
        try w.body(j, index);
        return index;
    }

    /// the types a signature gives for what a word takes, or leaves
    fn declared(w: *Writer, word: *const Word, takes: bool) Error![]const Ty {
        const sig = word.sig orelse return w.refuse("{s} needs a signature such as ( num str -- num )", .{word.name});
        var it = std.mem.tokenizeAny(u8, sig.text, " \t\r\n()");
        var out: std.ArrayList(Ty) = .empty;
        var after = false;
        while (it.next()) |t| {
            if (std.mem.eql(u8, t, "--")) {
                after = true;
                continue;
            }
            var ty: Ty = undefined;
            if (t[0] == '{') {
                const k = try w.scalar(if (t.len > 1) t[1..] else it.next() orelse "", word);
                const written = it.next() orelse "";
                const v = try w.scalar(std.mem.trimEnd(u8, written, "}"), word);
                if (!std.mem.endsWith(u8, written, "}")) _ = it.next();
                ty = .{ .kind = .map, .k = k, .v = v };
            } else ty = .{ .kind = try w.scalar(t, word) };
            if (after != takes) try out.append(w.a, ty);
        }
        return out.items;
    }

    fn scalar(w: *Writer, t: []const u8, word: *const Word) Error!Kind {
        if (std.mem.eql(u8, t, "num")) return .int;
        if (std.mem.eql(u8, t, "f64") or std.mem.eql(u8, t, "f32")) return .float;
        if (std.mem.eql(u8, t, "bool")) return .boolean;
        if (std.mem.eql(u8, t, "str")) return .str;
        if (t.len > 1 and (t[0] == 'i' or t[0] == 'u')) if (std.fmt.parseInt(u8, t[1..], 10)) |_| return .int else |_| {};
        return w.refuse("{s}: the type {s} is not translated yet", .{ word.name, t });
    }

    /// Follow the ops until the types before each are known, then write them.
    fn body(w: *Writer, j: *Job, index: usize) Failed!void {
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
            var step: Step = .{ .w = w, .j = j, .vars = &vars };
            try step.run(pc, states[pc].?);
            for (step.next.items) |to| {
                if (to.pc > ops.len) return w.refuse("{s}: a jump out of the word", .{j.word.name});
                if (to.pc != pc + 1) leaders[to.pc] = true;
                if (try w.meet(&states[to.pc], to.state, j)) try work.append(w.a, to.pc);
            }
        }
        const end = states[ops.len] orelse return w.refuse("{s} never ends", .{j.word.name});
        if (j.out) |said| {
            if (said.len != end.stack.len) return w.refuse("{s} does not leave what it says", .{j.word.name});
            for (said, end.stack) |x, y| if (!x.eql(y)) return w.refuse("{s} does not leave what it says", .{j.word.name});
        }
        j.out = end.stack;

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
            if (pc != 0 and leaders[pc]) {
                if (open) try code.print(w.a, "            continue :sw {d};\n", .{pc});
                if (open) try code.appendSlice(w.a, "        },\n") else try code.appendSlice(w.a, "        },\n");
                try code.print(w.a, "        {d} => {{\n", .{pc});
                open = true;
            }
            if (pc == ops.len) {
                try code.appendSlice(w.a, "            return .{ ");
                for (state.stack, 0..) |t, d| try code.print(w.a, "s{d}_{s}, ", .{ d, try t.tag(w.a) });
                try code.appendSlice(w.a, "};\n");
                open = false;
                continue;
            }
            var step: Step = .{ .w = w, .j = j, .vars = &vars };
            try step.run(pc, state);
            try code.appendSlice(w.a, step.text.items);
            open = step.falls;
        }
        if (switched) try code.appendSlice(w.a, "        },\n        else => unreachable,\n    }\n");

        var out: std.ArrayList(u8) = .empty;
        try out.print(w.a, "\n// {s}\nconst R{d} = struct {{ ", .{ j.word.name, index });
        for (j.out.?) |t| try out.print(w.a, "{s}, ", .{t.zig()});
        try out.print(w.a, "}};\nfn f{d}(h: *const rt.Host, depth: u32", .{index});
        for (j.in, 0..) |t, i| try out.print(w.a, ", a{d}: {s}", .{ i, t.zig() });
        try out.print(w.a, ") rt.Bail!R{d} {{\n    _ = &h;\n    if (depth > 10_000) return error.Bail;\n", .{index});
        for (vars.keys(), vars.values()) |name, t| try out.print(w.a, "    var {s}: {s} = undefined;\n    _ = &{s};\n", .{ name, t.zig(), name });
        for (j.in, 0..) |t, i| {
            const name = try std.fmt.allocPrint(w.a, "s{d}_{s}", .{ i, try t.tag(w.a) });
            if (!vars.contains(name)) try out.print(w.a, "    var {s}: {s} = undefined;\n    _ = &{s};\n", .{ name, t.zig(), name });
            try out.print(w.a, "    {s} = a{d};\n", .{ name, i });
        }
        try out.appendSlice(w.a, code.items);
        try out.appendSlice(w.a, "}\n");
        j.text = out.items;
    }

    /// Two ways to an op must bring the same stack. A local they disagree on is unset.
    fn meet(w: *Writer, at: *?State, new: State, j: *const Job) Error!bool {
        const old = at.* orelse {
            at.* = new;
            return true;
        };
        const same = old.stack.len == new.stack.len and for (old.stack, new.stack) |x, y| {
            if (!x.eql(y)) break false;
        } else true;
        if (!same) return w.refuse("{s}: the stack is not the same every way here", .{j.word.name});
        var changed = false;
        const locals = try w.a.dupe(?Ty, old.locals);
        for (locals, new.locals) |*l, n| {
            if (l.* != null and (n == null or !n.?.eql(l.*.?))) {
                l.* = null;
                changed = true;
            }
        }
        at.* = .{ .stack = old.stack, .locals = locals };
        return changed;
    }
};

/// One op: what it does to the types, the Zig for it, and where it goes on.
const Step = struct {
    w: *Writer,
    j: *const Job,
    vars: *std.StringArrayHashMapUnmanaged(Ty),
    text: std.ArrayList(u8) = .empty,
    next: std.ArrayList(struct { pc: usize, state: State }) = .empty,
    stack: std.ArrayList(Ty) = .empty,
    locals: []?Ty = &.{},
    /// whether the text goes on into the next op
    falls: bool = true,

    fn name(s: *Step, prefix: u8, i: usize, t: Ty) Failed![]const u8 {
        const n = try std.fmt.allocPrint(s.w.a, "{c}{d}_{s}", .{ prefix, i, try t.tag(s.w.a) });
        try s.vars.put(s.w.a, n, t);
        return n;
    }

    fn line(s: *Step, comptime f: []const u8, args: anytype) Failed!void {
        try s.text.appendSlice(s.w.a, "            ");
        try s.text.print(s.w.a, f ++ "\n", args);
    }

    const Item = struct { name: []const u8, ty: Ty };

    fn pop(s: *Step) Failed!Item {
        const t = s.stack.pop() orelse return error.Underflow;
        return .{ .name = try s.name('s', s.stack.items.len, t), .ty = t };
    }

    fn want(s: *Step, kind: Kind) Failed!Item {
        const x = try s.pop();
        if (x.ty.kind != kind) return s.w.refuse("{s}: a {s} where a {s} is needed", .{ s.j.word.name, @tagName(x.ty.kind), @tagName(kind) });
        return x;
    }

    /// push the value of `expression`
    fn push(s: *Step, t: Ty, comptime f: []const u8, args: anytype) Failed!void {
        const n = try s.name('s', s.stack.items.len, t);
        try s.stack.append(s.w.a, t);
        try s.line("{s} = " ++ f ++ ";", .{n} ++ args);
    }

    fn go(s: *Step, pc: usize) Failed!void {
        try s.next.append(s.w.a, .{ .pc = pc, .state = .{ .stack = try s.w.a.dupe(Ty, s.stack.items), .locals = s.locals } });
    }

    fn run(s: *Step, pc: usize, before: State) Failed!void {
        const a = s.w.a;
        try s.stack.appendSlice(a, before.stack);
        s.locals = try a.dupe(?Ty, before.locals);
        const int: Ty = .{ .kind = .int };
        switch (s.j.code.ops[pc]) {
            .push => |v| try s.literal(v),
            .local_get => |i| {
                const t = s.locals[i] orelse return s.w.refuse("{s}: a local that may not be set", .{s.j.word.name});
                const from = try s.name('l', i, t);
                try s.push(t, "{s}", .{from});
            },
            .local_set => |i| {
                const x = try s.pop();
                s.locals[i] = x.ty;
                try s.line("{s} = {s};", .{ try s.name('l', i, x.ty), x.name });
            },
            .call => |word| {
                if (s.w.vm.kernel.words.get("mark") == word) return s.mapWritten(pc);
                try s.call(word);
            },
            .jump => |n| {
                s.falls = false;
                try s.line("continue :sw {d};", .{pc + 1 + n});
                return s.go(pc + 1 + n);
            },
            .branch => |x| {
                const flag = try s.want(.boolean);
                try s.line("if (!{s}) continue :sw {d};", .{ flag.name, pc + 1 + x.to });
                try s.go(pc + 1 + x.to);
            },
            .loop_top => {},
            .back => |n| {
                s.falls = false;
                try s.line("continue :sw {d};", .{pc + 1 - n});
                return s.go(pc + 1 - n);
            },
            .for_start => |x| {
                var step: []const u8 = "1";
                if (x.stepped) step = (try s.want(.int)).name;
                const limit = try s.want(.int);
                const from = try s.want(.int);
                for ([_][]const u8{ from.name, limit.name, step }, x.slot..) |value, slot| {
                    s.locals[slot] = int;
                    try s.line("{s} = {s};", .{ try s.name('l', slot, int), value });
                }
                if (x.stepped) try s.line("if ({s} == 0) return error.Bail;", .{step});
            },
            .for_next => |x| {
                const i = try s.name('l', x.slot, int);
                const limit = try s.name('l', x.slot + 1, int);
                const step = try s.name('l', x.slot + 2, int);
                try s.line("if (if ({s} > 0) {s} >= {s} else {s} <= {s}) continue :sw {d};", .{ step, i, limit, i, limit, pc + 1 + x.exit });
                try s.go(pc + 1 + x.exit);
                try s.push(int, "{s}", .{i});
            },
            .for_back => |x| {
                const i = try s.name('l', x.slot, int);
                const limit = try s.name('l', x.slot + 1, int);
                const step = try s.name('l', x.slot + 2, int);
                s.falls = false;
                // a step past the largest number ends the loop
                try s.line("{s} = std.math.add(i64, {s}, {s}) catch {s};", .{ i, i, step, limit });
                try s.line("continue :sw {d};", .{pc + 1 - x.back});
                return s.go(pc + 1 - x.back);
            },
            else => return s.w.refuse("{s} has `{s}`, which is not translated yet", .{ s.j.word.name, @tagName(s.j.code.ops[pc]) }),
        }
        try s.go(pc + 1);
    }

    fn literal(s: *Step, v: Value) Failed!void {
        switch (v) {
            .int => |x| try s.push(.{ .kind = .int }, "@as(i64, {d})", .{x}),
            .float => |x| try s.push(.{ .kind = .float }, "@as(f64, @bitCast(@as(u64, {d})))", .{@as(u64, @bitCast(x))}),
            .boolean => |x| try s.push(.{ .kind = .boolean }, "{}", .{x}),
            .str => |x| try s.push(.{ .kind = .str }, "\"{f}\"", .{std.zig.fmtString(x)}),
            .map => |m| try s.constantMap(m),
            else => return s.w.refuse("{s}: a {s} is not translated yet", .{ s.j.word.name, @tagName(v) }),
        }
    }

    /// a map written out stays where it is as long as the translation does
    fn constantMap(s: *Step, m: *const Map) Failed!void {
        var t: Ty = .{ .kind = .map };
        const entries = try s.w.a.alloc(Map.Entry, m.count);
        m.copyTo(entries);
        for (entries, 0..) |e, i| {
            const k = kindOf(e.key) orelse return s.w.refuse("{s}: a map with such keys is not translated yet", .{s.j.word.name});
            const x = kindOf(e.value) orelse return s.w.refuse("{s}: a map with such values is not translated yet", .{s.j.word.name});
            if (i > 0 and (k != t.k or x != t.v)) return s.w.refuse("{s}: a map of mixed types is not translated yet", .{s.j.word.name});
            t.k = k;
            t.v = x;
        }
        const at = for (s.w.maps.items, 0..) |had, i| {
            if (had == m) break i;
        } else s.w.maps.items.len;
        if (at == s.w.maps.items.len) try s.w.maps.append(s.w.a, m);
        try s.push(t, "h.maps[{d}]", .{at});
    }

    /// `{ "a" 1 }` in a body: mark, the values, mark>map. All constants, one map.
    fn mapWritten(s: *Step, pc: usize) Failed!void {
        const vm = s.w.vm;
        const ops = s.j.code.ops;
        var end = pc + 1;
        while (end < ops.len and ops[end] == .push) end += 1;
        const count = end - pc - 1;
        if (end >= ops.len or ops[end] != .call or vm.kernel.words.get("mark>map") != ops[end].call or count % 2 != 0)
            return s.w.refuse("{s}: only a map written with constants is translated yet", .{s.j.word.name});
        const made = try s.w.literals.getOrPut(s.w.a, &ops[pc]);
        if (!made.found_existing) {
            const m = try vm.a.create(Map);
            m.* = .{};
            var i = pc + 1;
            while (i < end) : (i += 2) m.* = try m.put(vm.a, ops[i].push, ops[i + 1].push);
            made.value_ptr.* = m;
        }
        try s.constantMap(made.value_ptr.*);
        try s.go(end + 1);
        // the ops between are done with
        s.falls = true;
    }

    fn call(s: *Step, word: *const Word) Failed!void {
        const vm = s.w.vm;
        const wname = word.name;
        const is = struct {
            fn f(x: []const u8, y: []const u8) bool {
                return std.mem.eql(u8, x, y);
            }
        }.f;
        if (vm.kernel.words.get(wname) == word and try s.core(wname)) return;
        const code = switch (word.impl) {
            .code => |c| c,
            else => return s.w.refuse("{s} calls {s}, which is not translated yet", .{ s.j.word.name, wname }),
        };
        if (is(wname, "gear-call")) return s.w.refuse("{s} calls {s}", .{ s.j.word.name, wname });
        // a word translated before is written again from what it was
        var body = code;
        if (vm.gears.items.len > 0) for (vm.gears.items) |g| {
            const gear: *const Gear = @ptrCast(@alignCast(g));
            if (code.ops.len == 2 and code.ops[1] == .call and std.mem.eql(u8, code.ops[1].call.name, "gear-call") and
                gear == @as(*const Gear, @ptrCast(@alignCast(vm.gears.items[@intCast(code.ops[0].push.int)])))) body = gear.plain.impl.code;
        };
        if (word != s.w.root and vm.kernel.words.get(wname) != word) for (s.w.deps.items) |d| {
            if (d.word == word) break;
        } else try s.w.deps.append(s.w.a, .{ .word = word, .impl = word.impl });
        // how much it takes: what its signature says, or as little as it can do with
        var nin: usize = if (word.sig) |sig| sig.in.len else 0;
        const index = while (true) : (nin += 1) {
            if (nin > s.stack.items.len) return error.Underflow;
            const in = try s.w.a.dupe(Ty, s.stack.items[s.stack.items.len - nin ..]);
            break s.w.job(word, body, in) catch |e| switch (e) {
                error.Underflow => if (word.sig != null) return s.w.refuse("{s} takes more than it says", .{wname}) else continue,
                else => return e,
            };
        };
        const callee = s.w.jobs.items[index];
        const base = s.stack.items.len - nin;
        try s.line("{{", .{});
        var args: std.ArrayList(u8) = .empty;
        for (s.stack.items[base..], base..) |t, d| try args.print(s.w.a, ", {s}", .{try s.name('s', d, t)});
        try s.line("    const r = try f{d}(h, depth + 1{s});", .{ index, args.items });
        try s.line("    _ = &r;", .{});
        s.stack.shrinkRetainingCapacity(base);
        for (callee.out.?, 0..) |t, i| try s.push(t, "r[{d}]", .{i});
        try s.line("}}", .{});
    }

    /// a word of the kernel that is written out; false for one to be followed into
    fn core(s: *Step, w: []const u8) Failed!bool {
        const a = s.w.a;
        const eq = struct {
            fn f(x: []const u8, y: []const u8) bool {
                return std.mem.eql(u8, x, y);
            }
        }.f;
        const flag: Ty = .{ .kind = .boolean };
        const int: Ty = .{ .kind = .int };
        const text: Ty = .{ .kind = .str };
        const n = s.stack.items.len;
        if (eq(w, "dup")) {
            const x = try s.pop();
            try s.stack.append(a, x.ty);
            try s.push(x.ty, "{s}", .{x.name});
        } else if (eq(w, "drop")) {
            _ = try s.pop();
        } else if (eq(w, "over")) {
            if (n < 2) return error.Underflow;
            const t = s.stack.items[n - 2];
            try s.push(t, "{s}", .{try s.name('s', n - 2, t)});
        } else if (eq(w, "swap")) {
            const y = try s.pop();
            const x = try s.pop();
            try s.line("{{", .{});
            try s.line("    const x = {s};", .{x.name});
            try s.line("    const y = {s};", .{y.name});
            try s.push(y.ty, "y", .{});
            try s.push(x.ty, "x", .{});
            try s.line("}}", .{});
        } else if (eq(w, "+") or eq(w, "-") or eq(w, "*") or eq(w, "/")) {
            const y = try s.pop();
            const x = try s.pop();
            const op: []const u8 = if (eq(w, "+")) "add" else if (eq(w, "-")) "sub" else if (eq(w, "*")) "mul" else "div";
            if (x.ty.kind == .int and y.ty.kind == .int) {
                try s.push(int, "try rt.{s}({s}, {s})", .{ op, x.name, y.name });
            } else {
                const l = try s.asFloat(x);
                const r = try s.asFloat(y);
                if (eq(w, "/")) try s.push(.{ .kind = .float }, "try rt.fdiv({s}, {s})", .{ l, r }) else try s.push(.{ .kind = .float }, "{s} {s} {s}", .{ l, w, r });
            }
        } else if (eq(w, "mod")) {
            const y = try s.want(.int);
            const x = try s.want(.int);
            try s.push(int, "try rt.mod({s}, {s})", .{ x.name, y.name });
        } else if (eq(w, "<") or eq(w, "=")) {
            const y = try s.pop();
            const x = try s.pop();
            const op: []const u8 = if (eq(w, "<")) "<" else "==";
            if (x.ty.kind == .str and y.ty.kind == .str and eq(w, "=")) {
                try s.push(flag, "std.mem.eql(u8, {s}, {s})", .{ x.name, y.name });
            } else if (x.ty.kind == y.ty.kind and (x.ty.kind == .int or (x.ty.kind == .boolean and eq(w, "=")))) {
                try s.push(flag, "{s} {s} {s}", .{ x.name, op, y.name });
            } else try s.push(flag, "{s} {s} {s}", .{ try s.asFloat(x), op, try s.asFloat(y) });
        } else if (eq(w, "not")) {
            const x = try s.want(.boolean);
            try s.push(flag, "!{s}", .{x.name});
        } else if (eq(w, "and") or eq(w, "or")) {
            const y = try s.want(.boolean);
            const x = try s.want(.boolean);
            try s.push(flag, "{s} {s} {s}", .{ x.name, w, y.name });
        } else if (eq(w, "length")) {
            const x = try s.pop();
            switch (x.ty.kind) {
                .str => try s.push(int, "@as(i64, @intCast({s}.len))", .{x.name}),
                .map => try s.push(int, "h.map_len({s})", .{x.name}),
                else => return s.w.refuse("{s}: length of a {s} is not translated yet", .{ s.j.word.name, @tagName(x.ty.kind) }),
            }
        } else if (eq(w, "concat")) {
            const y = try s.want(.str);
            const x = try s.want(.str);
            try s.push(text, "try rt.concat(h, {s}, {s})", .{ x.name, y.name });
        } else if (eq(w, "upper")) {
            const x = try s.want(.str);
            try s.push(text, "try rt.upper(h, {s})", .{x.name});
        } else if (eq(w, ">str")) {
            const x = try s.want(.int);
            try s.push(text, "try rt.toStr(h, {s})", .{x.name});
        } else if (eq(w, "get")) {
            const key = try s.pop();
            const m = try s.want(.map);
            try s.expect(key, m.ty.k);
            try s.push(.{ .kind = m.ty.v }, "{s}(try rt.get(h, {s}, {s}({s}), .{s}, .{s})){s}", .{
                opener(m.ty.v), m.name, boxer(m.ty.k), key.name, @tagName(m.ty.k), @tagName(m.ty.v), closer(m.ty.v),
            });
        } else if (eq(w, "at-or")) {
            const other = try s.pop();
            const key = try s.pop();
            const m = try s.want(.map);
            try s.expect(key, m.ty.k);
            try s.expect(other, m.ty.v);
            try s.push(.{ .kind = m.ty.v }, "{s}(try rt.atOr(h, {s}, {s}({s}), .{s}, .{s}, {s}({s}))){s}", .{
                opener(m.ty.v),   m.name,           boxer(m.ty.k), key.name,   @tagName(m.ty.k),
                @tagName(m.ty.v), boxer(m.ty.v),    other.name,    closer(m.ty.v),
            });
        } else if (eq(w, "has?")) {
            const key = try s.pop();
            const m = try s.want(.map);
            try s.expect(key, m.ty.k);
            try s.push(flag, "rt.has(h, {s}, {s}({s}), .{s})", .{ m.name, boxer(m.ty.k), key.name, @tagName(m.ty.k) });
        } else if (eq(w, "assoc")) {
            const x = try s.pop();
            const key = try s.pop();
            const m = try s.want(.map);
            // an empty map takes the types of the first thing put in it
            var t = m.ty;
            t.k = key.ty.kind;
            t.v = x.ty.kind;
            if (t.k == .map or t.v == .map) return s.w.refuse("{s}: a map in a map is not translated yet", .{s.j.word.name});
            try s.push(t, "try rt.put(h, {s}, {s}({s}), .{s}, {s}({s}), .{s})", .{
                m.name, boxer(t.k), key.name, @tagName(t.k), boxer(t.v), x.name, @tagName(t.v),
            });
        } else return false;
        return true;
    }

    fn expect(s: *Step, x: Item, kind: Kind) Failed!void {
        if (x.ty.kind != kind) return s.w.refuse("{s}: a {s} where the map has {s}", .{ s.j.word.name, @tagName(x.ty.kind), @tagName(kind) });
    }

    fn asFloat(s: *Step, x: Item) Failed![]const u8 {
        return switch (x.ty.kind) {
            .float => x.name,
            .int => std.fmt.allocPrint(s.w.a, "rt.float({s})", .{x.name}),
            else => s.w.refuse("{s}: a {s} where a number is needed", .{ s.j.word.name, @tagName(x.ty.kind) }),
        };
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

fn vmOf(ctx: *anyopaque) *Vm {
    return @ptrCast(@alignCast(ctx));
}
fn mapOf(p: *const anyopaque) *const Map {
    return @ptrCast(@alignCast(p));
}
/// Before making something: the translated code's values are on the machine stack and in
/// registers, where the collector looks, so it may run here.
fn making(ctx: *anyopaque) *Vm {
    const vm = vmOf(ctx);
    vm.maybeCollect() catch {};
    return vm;
}
fn hConcat(ctx: *anyopaque, x: *const Slot, y: *const Slot, out: *Slot) callconv(.c) u32 {
    const r = std.mem.concat(making(ctx).a, u8, &.{ rt.text(x.*), rt.text(y.*) }) catch return 1;
    out.* = rt.str(r);
    return 0;
}
fn hUpper(ctx: *anyopaque, x: *const Slot, out: *Slot) callconv(.c) u32 {
    const r = std.ascii.allocUpperString(making(ctx).a, rt.text(x.*)) catch return 1;
    out.* = rt.str(r);
    return 0;
}
fn hToStr(ctx: *anyopaque, x: i64, out: *Slot) callconv(.c) u32 {
    const r = std.fmt.allocPrint(making(ctx).a, "{d}", .{x}) catch return 1;
    out.* = rt.str(r);
    return 0;
}
fn hGet(_: *anyopaque, m: *const anyopaque, key: *const Slot, k: Kind, v: Kind, out: *Slot) callconv(.c) u32 {
    const x = mapOf(m).get(toValue(key.*, k)) orelse return 2;
    out.* = toSlot(x, v) orelse return 1;
    return 0;
}
fn hHas(_: *anyopaque, m: *const anyopaque, key: *const Slot, k: Kind) callconv(.c) u32 {
    return @intFromBool(mapOf(m).get(toValue(key.*, k)) != null);
}
fn hPut(ctx: *anyopaque, m: *const anyopaque, key: *const Slot, k: Kind, x: *const Slot, v: Kind, out: *Slot) callconv(.c) u32 {
    const a = making(ctx).a;
    const made = a.create(Map) catch return 1;
    made.* = mapOf(m).put(a, toValue(key.*, k), toValue(x.*, v)) catch return 1;
    out.* = .{ .ptr = @ptrCast(made) };
    return 0;
}
fn hLen(m: *const anyopaque) callconv(.c) i64 {
    return @intCast(mapOf(m).count);
}

/// ( args... n -- results... )  what a translated word runs
fn gearCall(vm: *Vm) Error!void {
    const n = try vm.popInt();
    if (n < 0 or n >= vm.gears.items.len) return error.OutOfRange;
    const g: *const Gear = @ptrCast(@alignCast(vm.gears.items[@intCast(n)]));
    // a word written into the code and since redefined: the code is out of date
    for (g.deps) |d| if (!std.meta.eql(d.word.impl, d.impl)) return vm.callWord(g.plain);
    if (vm.stack.items.len < g.in.len) return error.StackUnderflow;
    const given = vm.stack.items[vm.stack.items.len - g.in.len ..];
    var args: [abi.max_params]Slot = undefined;
    for (args[0..g.in.len], g.in, given) |*s, t, v| s.* = toSlot(v, t.kind) orelse return vm.callWord(g.plain);
    var out: [abi.max_results]Slot = @splat(.{});
    const host: rt.Host = .{
        .ctx = vm,
        .maps = @ptrCast(g.maps.ptr),
        .concat = hConcat,
        .upper = hUpper,
        .to_str = hToStr,
        .map_get = hGet,
        .map_has = hHas,
        .map_put = hPut,
        .map_len = hLen,
    };
    if (g.entry(&host, &args, &out) != 0) return vm.callWord(g.plain);
    vm.stack.shrinkRetainingCapacity(vm.stack.items.len - g.in.len);
    for (g.out, out[0..g.out.len]) |t, x| try vm.push(toValue(x, t.kind));
}

// ---------------------------------------------------------------- building --

fn build(w: *Writer, source: []const u8) Error![:0]const u8 {
    const vm = w.vm;
    const io = vm.io orelse return w.refuse("no files here", .{});
    const zig: []const u8 = if (std.c.getenv("PASTICHE_ZIG")) |z| std.mem.span(z) else "zig";
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    for ([_][]const u8{ zig, source, rt_src, abi_src }) |part| h.update(part);
    const hex = std.fmt.bytesToHex(h.finalResult()[0..16].*, .lower);
    const folder = try std.fs.path.join(vm.a, &.{ try native.cacheFolder(vm), &hex });
    const lib = try std.fs.path.joinZ(vm.a, &.{ folder, "gear.so" });
    const dir = Io.Dir.cwd();
    if (dir.access(io, lib, .{})) |_| return lib else |_| {}
    dir.createDirPath(io, folder) catch return w.refuse("cannot write in {s}", .{folder});
    for ([_][2][]const u8{ .{ "gear.zig", source }, .{ "rt.zig", rt_src }, .{ "abi.zig", abi_src } }) |f| {
        const p = try std.fs.path.join(vm.a, &.{ folder, f[0] });
        dir.writeFile(io, .{ .sub_path = p, .data = f[1] }) catch return w.refuse("cannot write {s}", .{p});
    }
    const part = try std.fmt.allocPrintSentinel(vm.a, "{s}.{d}", .{ lib, std.c.getpid() }, 0);
    const at = struct {
        fn f(a: std.mem.Allocator, flag: []const u8, d: []const u8, file: []const u8) ![]const u8 {
            return std.mem.concat(a, u8, &.{ flag, d, "/", file });
        }
    }.f;
    const r = std.process.run(vm.a, io, .{ .argv = &.{
        zig,
        "build-lib",
        "-dynamic",
        "-OReleaseSafe",
        "-fstrip",
        "-lc",
        "--dep",
        "rt",
        try at(vm.a, "-Mroot=", folder, "gear.zig"),
        "--dep",
        "abi",
        try at(vm.a, "-Mrt=", folder, "rt.zig"),
        try at(vm.a, "-Mabi=", folder, "abi.zig"),
        "--name",
        "gear",
        try std.mem.concat(vm.a, u8, &.{ "-femit-bin=", part }),
    } }) catch |e| return w.refuse("cannot run {s}: {s} (set PASTICHE_ZIG)", .{ zig, @errorName(e) });
    if (r.term != .exited or r.term.exited != 0) {
        std.debug.print("{s}", .{r.stderr});
        return w.refuse("zig could not build the translation in {s}", .{folder});
    }
    if (std.c.rename(part.ptr, lib.ptr) != 0) return w.refuse("cannot write {s}", .{lib});
    return lib;
}

fn isGear(vm: *const Vm, code: *const Code) bool {
    return code.ops.len == 2 and code.ops[1] == .call and code.ops[1].call == vm.kernel.words.get("gear-call").?;
}

/// `to-zig: name`
fn toZig(vm: *Vm) Error!void {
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
    const in = try w.declared(word, true);
    if (in.len > abi.max_params) return w.refuse("{s} takes too much", .{name});
    const root = w.job(word, code, in) catch |e| switch (e) {
        error.Underflow => return w.refuse("{s} takes more than it says", .{name}),
        else => |x| return x,
    };
    const out = w.jobs.items[root].out.?;
    if (out.len > abi.max_results) return w.refuse("{s} leaves too much", .{name});

    var src: std.ArrayList(u8) = .empty;
    try src.appendSlice(w.a, "const std = @import(\"std\");\nconst rt = @import(\"rt\");\npub const panic = rt.panic;\n");
    for (w.jobs.items) |j| try src.appendSlice(w.a, j.text);
    try src.appendSlice(w.a, "\nexport fn gear_entry(h: *const rt.Host, args: [*]const rt.Slot, out: [*]rt.Slot) callconv(.c) u32 {\n    _ = &args;\n    _ = &out;\n");
    try src.print(w.a, "    const r = f{d}(h, 0", .{root});
    for (in, 0..) |t, i| switch (t.kind) {
        .int => try src.print(w.a, ", args[{d}].int", .{i}),
        .float => try src.print(w.a, ", args[{d}].float", .{i}),
        .boolean => try src.print(w.a, ", args[{d}].int != 0", .{i}),
        .str => try src.print(w.a, ", rt.text(args[{d}])", .{i}),
        .map => try src.print(w.a, ", rt.map(args[{d}])", .{i}),
    };
    try src.appendSlice(w.a, ") catch return 1;\n    _ = &r;\n");
    for (out, 0..) |t, i| {
        const value = try std.fmt.allocPrint(w.a, "r[{d}]", .{i});
        try src.print(w.a, "    out[{d}] = {s}({s});\n", .{ i, boxer(t.kind), value });
    }
    try src.appendSlice(w.a, "    return 0;\n}\n");

    const lib = try build(&w, src.items);
    const handle = std.c.dlopen(lib.ptr, .{ .NOW = true }) orelse return w.refuse("cannot open {s}", .{lib});
    const entry = std.c.dlsym(handle, "gear_entry") orelse return w.refuse("{s} is not a translation", .{lib});

    const plain = try vm.a.create(Word);
    plain.* = word.*;
    const g = try vm.a.create(Gear);
    g.* = .{
        .entry = @ptrCast(@alignCast(entry)),
        .in = try vm.a.dupe(Ty, in),
        .out = try vm.a.dupe(Ty, out),
        .plain = plain,
        .deps = try vm.a.dupe(Dep, w.deps.items),
        .maps = try vm.a.dupe(*const Map, w.maps.items),
        .source = try vm.a.dupe(u8, src.items),
    };
    const index = vm.gears.items.len;
    try vm.gears.append(vm.a, g);
    const ops = try vm.a.dupe(vm_mod.Op, &.{ .{ .push = .{ .int = @intCast(index) } }, .{ .call = vm.kernel.words.get("gear-call").? } });
    const made = try vm.a.create(Code);
    made.* = .{ .ops = ops, .nslots = 0, .name = word.name };
    word.impl = .{ .code = made };
}

/// `see-zig: name` prints what `to-zig:` wrote
fn seeZig(vm: *Vm) Error!void {
    const name = try vm.nextWordToken();
    if (vm.lookup(name)) |word| if (word.impl == .code) {
        const ops = word.impl.code.ops;
        if (ops.len == 2 and ops[1] == .call and std.mem.eql(u8, ops[1].call.name, "gear-call")) {
            const g: *const Gear = @ptrCast(@alignCast(vm.gears.items[@intCast(ops[0].push.int)]));
            try vm.out.writeAll(g.source);
            return;
        }
    };
    vm.err_token = try std.fmt.allocPrint(vm.a, "{s} has not been translated", .{name});
    return error.Failed;
}

pub const Entry = struct { []const u8, *const fn (*Vm) Error!void };
pub const words = [_]Entry{.{ "gear-call", gearCall }};
pub const immediates = [_]Entry{ .{ "to-zig:", toZig }, .{ "see-zig:", seeZig } };
