//! `tostackspeak name`: write a word that uses locals again, in stack words only.
//!
//! The body is first run on names instead of values, which gives the calls it makes and
//! what each takes. Then, before each call, a short run of stack words is searched for that
//! puts its arguments on top and keeps below them what is still needed. It does this for a
//! straight line of words: no `if`, no loops, no quotations.
const std = @import("std");
const vm_mod = @import("vm.zig");
const types = @import("types.zig");
const Vm = vm_mod.Vm;
const Word = vm_mod.Word;
const Value = vm_mod.Value;
const Error = vm_mod.Error;

/// a value: below `literal_bit` one that is computed, above it a literal in `lits`
const Id = u32;
const literal_bit: Id = 1 << 31;

const Step = struct { word: *Word, args: []const Id, results: []const Id };

const Shuffle = struct { text: []const u8, takes: u8, gives: []const u8 };
const shuffles = [_]Shuffle{
    // what each leaves, by position in what it takes, deepest first
    .{ .text = "swap", .takes = 2, .gives = &.{ 1, 0 } },
    .{ .text = "dup", .takes = 1, .gives = &.{ 0, 0 } },
    .{ .text = "over", .takes = 2, .gives = &.{ 0, 1, 0 } },
    .{ .text = "rot", .takes = 3, .gives = &.{ 1, 2, 0 } },
    .{ .text = "drop", .takes = 1, .gives = &.{} },
    .{ .text = "nip", .takes = 2, .gives = &.{1} },
    .{ .text = "tuck", .takes = 2, .gives = &.{ 1, 0, 1 } },
    .{ .text = "2dup", .takes = 2, .gives = &.{ 0, 1, 0, 1 } },
} ++ picks(2, 8);

/// `n pick`, which copies the value `n` below the top
fn picks(comptime from: u8, comptime to: u8) [to - from + 1]Shuffle {
    var all: [to - from + 1]Shuffle = undefined;
    for (&all, from..) |*s, n| {
        var gives: [n + 2]u8 = undefined;
        for (gives[0 .. n + 1], 0..) |*g, i| g.* = i;
        gives[n + 1] = 0;
        const fixed = gives;
        s.* = .{ .text = std.fmt.comptimePrint("{d} pick", .{n}), .takes = n + 1, .gives = &fixed };
    }
    return all;
}

/// how many stack words are tried in a row, and how many stacks are looked at
const max_moves = 6;
const max_states = 40_000;
const max_stack = 12;

const Writer = struct {
    vm: *Vm,
    a: std.mem.Allocator,
    lits: std.ArrayList([]const u8) = .empty,
    out: std.ArrayList(u8) = .empty,
    /// the stack as the words written so far leave it
    stack: std.ArrayList(Id) = .empty,

    fn refuse(w: *Writer, comptime fmt: []const u8, args: anytype) Error {
        w.vm.err_token = std.fmt.allocPrint(w.vm.a, "tostackspeak: " ++ fmt, args) catch return error.OutOfMemory;
        return error.Failed;
    }

    fn say(w: *Writer, text: []const u8) Error!void {
        try w.out.append(w.a, ' ');
        try w.out.appendSlice(w.a, text);
    }

    fn literal(w: *Writer, v: Value) Error!Id {
        switch (v) {
            .int, .rat, .float, .boolean, .str, .kw, .nil => {},
            else => return w.refuse("it holds a value that cannot be written back, such as a quotation", .{}),
        }
        var text: std.Io.Writer.Allocating = .init(w.a);
        vm_mod.writeValue(&text.writer, v, true) catch return error.OutOfMemory;
        try w.lits.append(w.a, text.written());
        return literal_bit | @as(Id, @intCast(w.lits.items.len - 1));
    }

    /// how many values a call takes and leaves
    fn arity(w: *Writer, word: *Word) Error![2]usize {
        if (word.sig) |s| return .{ s.in.len, s.out.len };
        return switch (try types.infer(w.vm, w.a, word)) {
            .effect => |e| .{ e.in.len, e.out.len },
            .declared => |s| .{ s.in.len, s.out.len },
            else => w.refuse("cannot tell what `{s}` takes and leaves", .{word.name}),
        };
    }

    /// Is `s` what is wanted: `args` on top, and below them each of `keep`?
    fn fits(s: []const Id, args: []const Id, keep: []const Id, goal: Goal) bool {
        if (s.len < args.len) return false;
        const below = s[0 .. s.len - args.len];
        if (!std.mem.eql(Id, s[below.len..], args)) return false;
        if (goal == .exact) return below.len == 0;
        for (keep) |k| if (std.mem.indexOfScalar(Id, below, k) == null) return false;
        if (goal == .loose) return true;
        // nothing dead, and nothing twice
        for (below, 0..) |x, i| {
            if (std.mem.indexOfScalar(Id, keep, x) == null) return false;
            if (std.mem.indexOfScalar(Id, below[i + 1 ..], x) != null) return false;
        }
        return true;
    }

    /// only what is asked; or that with no dead value left below; or just in place
    const Goal = enum { exact, tidy, loose };

    const Node = struct { stack: []const Id, from: usize, text: []const u8, depth: u8 };

    /// The fewest stack words that make the stack fit, or null if none was found.
    /// `other` is a second order of the arguments that does as well.
    fn search(w: *Writer, args: []const Id, other: ?[]const Id, keep: []const Id, goal: Goal) Error!bool {
        var nodes: std.ArrayList(Node) = .empty;
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        try nodes.append(w.a, .{ .stack = try w.a.dupe(Id, w.stack.items), .from = 0, .text = "", .depth = 0 });
        var at: usize = 0;
        while (at < nodes.items.len) : (at += 1) {
            const n = nodes.items[at];
            if (fits(n.stack, args, keep, goal) or (other != null and fits(n.stack, other.?, keep, goal))) {
                var path: std.ArrayList([]const u8) = .empty;
                var i = at;
                while (i != 0) : (i = nodes.items[i].from) try path.append(w.a, nodes.items[i].text);
                while (path.pop()) |text| try w.say(text);
                w.stack.clearRetainingCapacity();
                try w.stack.appendSlice(w.a, n.stack);
                return true;
            }
            if (n.depth == max_moves or nodes.items.len > max_states) continue;
            for (shuffles) |m| {
                if (n.stack.len < m.takes) continue;
                const base = n.stack.len - m.takes;
                if (base + m.gives.len > max_stack) continue;
                const next = try w.a.alloc(Id, base + m.gives.len);
                @memcpy(next[0..base], n.stack[0..base]);
                for (m.gives, next[base..]) |from, *to| to.* = n.stack[base + from];
                try w.visit(&nodes, &seen, .{ .stack = next, .from = at, .text = m.text, .depth = n.depth + 1 });
            }
            // a literal is written where it is wanted
            for (args) |x| if (x & literal_bit != 0 and n.stack.len < max_stack) {
                const next = try std.mem.concat(w.a, Id, &.{ n.stack, &.{x} });
                try w.visit(&nodes, &seen, .{ .stack = next, .from = at, .text = w.lits.items[x & ~literal_bit], .depth = n.depth + 1 });
            };
        }
        return false;
    }

    fn visit(w: *Writer, nodes: *std.ArrayList(Node), seen: *std.StringHashMapUnmanaged(void), n: Node) Error!void {
        const got = try seen.getOrPut(w.a, std.mem.sliceAsBytes(n.stack));
        if (!got.found_existing) try nodes.append(w.a, n);
    }

    /// Put `args` on top, keeping `keep`.
    fn arrange(w: *Writer, args: []const Id, other: ?[]const Id, keep: []const Id) Error!void {
        if (try w.search(args, other, keep, .tidy)) return;
        // a dead value that is out of reach stays until the end
        if (try w.search(args, other, keep, .loose)) return;
        // copy each argument up: longer, and leaves what is dead for the end
        for (args) |x| {
            if (x & literal_bit != 0) {
                try w.say(w.lits.items[x & ~literal_bit]);
            } else {
                const i = std.mem.lastIndexOfScalar(Id, w.stack.items, x) orelse return w.refuse("lost a value", .{});
                const deep = w.stack.items.len - 1 - i;
                try w.say(switch (deep) {
                    0 => "dup",
                    1 => "over",
                    else => try std.fmt.allocPrint(w.a, "{d} pick", .{deep}),
                });
            }
            try w.stack.append(w.a, x);
        }
    }

    /// Leave exactly `results`.
    fn finish(w: *Writer, results: []const Id) Error!void {
        if (try w.search(results, null, &.{}, .exact)) return;
        try w.arrange(results, null, &.{});
        while (w.stack.items.len > results.len) {
            const junk = w.stack.items.len - results.len;
            switch (results.len) {
                0 => {
                    try w.say("drop");
                    _ = w.stack.pop();
                },
                1 => {
                    try w.say("nip");
                    _ = w.stack.orderedRemove(junk - 1);
                },
                2 => {
                    try w.say("rot drop");
                    _ = w.stack.orderedRemove(junk - 1);
                },
                else => return w.refuse("too many values to tidy away by hand", .{}),
            }
        }
    }

    fn run(w: *Writer, word: *Word) Error!void {
        const code = switch (word.impl) {
            .code => |c| c,
            else => return w.refuse("`{s}` is not a definition of yours", .{word.name}),
        };
        const n = try w.arity(word);
        var next: Id = 0;
        var names: std.ArrayList(Id) = .empty;
        while (next < n[0]) : (next += 1) try names.append(w.a, next);
        try w.stack.appendSlice(w.a, names.items);
        const locals = try w.a.alloc(?Id, code.nslots);
        @memset(locals, null);
        var steps: std.ArrayList(Step) = .empty;

        for (code.ops) |op| switch (op) {
            .push => |v| try names.append(w.a, try w.literal(v)),
            .local_set => |slot| locals[slot] = names.pop() orelse return w.refuse("the stack runs out", .{}),
            .local_get => |slot| try names.append(w.a, locals[slot] orelse return w.refuse("a local is read before it is set", .{})),
            .call => |called| {
                if (w.vm.lookup(called.name) != called) return w.refuse("`{s}` cannot be written by name", .{called.name});
                if (std.mem.eql(u8, called.name, "depth") or std.mem.eql(u8, called.name, "pick"))
                    return w.refuse("`{s}` looks into the stack, which would change", .{called.name});
                const takes, const gives = try w.arity(called);
                if (names.items.len < takes) return w.refuse("the stack runs out at `{s}`", .{called.name});
                const top = names.items[names.items.len - takes ..];
                // dup, swap and their like only move names about
                const shuffle = for (shuffles[0..8]) |m| {
                    if (std.mem.eql(u8, m.text, called.name) and m.takes == takes) break m;
                } else null;
                const args = try w.a.dupe(Id, top);
                names.shrinkRetainingCapacity(names.items.len - takes);
                if (shuffle) |m| {
                    for (m.gives) |from| try names.append(w.a, args[from]);
                    continue;
                }
                const results = try w.a.alloc(Id, gives);
                for (results) |*r| {
                    r.* = next;
                    next += 1;
                    try names.append(w.a, r.*);
                }
                try steps.append(w.a, .{ .word = called, .args = args, .results = results });
            },
            else => return w.refuse("it can only do a straight line of words: no `if`, loop, `match` or `try`", .{}),
        };

        // as the word has them, and again taking the cheapest first: the shorter is written
        const start = try w.a.dupe(Id, w.stack.items);
        try w.emit(steps.items, names.items, false);
        const straight = try w.a.dupe(u8, w.out.items);
        w.out.clearRetainingCapacity();
        w.stack.clearRetainingCapacity();
        try w.stack.appendSlice(w.a, start);
        try w.emit(steps.items, names.items, true);
        if (std.mem.count(u8, straight, " ") <= std.mem.count(u8, w.out.items, " ")) {
            w.out.clearRetainingCapacity();
            try w.out.appendSlice(w.a, straight);
        }
    }

    /// Is `word` the kernel's own, and one of `names`?
    fn isKernel(w: *Writer, word: *Word, names: []const []const u8) bool {
        for (names) |n| if (std.mem.eql(u8, word.name, n)) return w.vm.kernel.words.get(n) == word;
        return false;
    }

    /// the arguments the other way round, for a word that does not mind
    fn swapped(w: *Writer, s: Step) Error!?[]const Id {
        if (s.args.len != 2 or !w.isKernel(s.word, &.{ "+", "*", "=" })) return null;
        return try w.a.dupe(Id, &.{ s.args[1], s.args[0] });
    }

    /// arithmetic only computes, so it may be done in another order
    fn movable(w: *Writer, s: Step) bool {
        return w.isKernel(s.word, &.{ "+", "-", "*", "=", "<" });
    }

    /// Bring up what `todo[at]` takes.
    fn prepare(w: *Writer, todo: []const Step, at: usize, names: []const Id) Error!void {
        var keep: std.ArrayList(Id) = .empty;
        for (todo, 0..) |later, i| if (i != at) {
            for (later.args) |x| try w.wanted(&keep, x);
        };
        for (names) |x| try w.wanted(&keep, x);
        try w.arrange(todo[at].args, try w.swapped(todo[at]), keep.items);
    }

    /// add `x` to `keep`, if it is on the stack and not there already
    fn wanted(w: *Writer, keep: *std.ArrayList(Id), x: Id) Error!void {
        if (std.mem.indexOfScalar(Id, keep.items, x) != null) return;
        if (std.mem.indexOfScalar(Id, w.stack.items, x) == null) return;
        try keep.append(w.a, x);
    }

    /// Is all that `s` takes made?
    fn ready(todo: []const Step, s: Step) bool {
        for (todo) |other| for (other.results) |r| {
            if (std.mem.indexOfScalar(Id, s.args, r) != null) return false;
        };
        return true;
    }

    fn emit(w: *Writer, steps: []const Step, names: []const Id, reorder: bool) Error!void {
        var todo: std.ArrayList(Step) = .empty;
        try todo.appendSlice(w.a, steps);
        while (todo.items.len > 0) {
            var pick: usize = 0;
            if (reorder and w.movable(todo.items[0])) {
                var fewest: usize = std.math.maxInt(usize);
                for (todo.items, 0..) |s, i| {
                    // nothing passes a word that does more than compute
                    if (!w.movable(s)) break;
                    if (!ready(todo.items, s)) continue;
                    // try it, count the words it needs, and take them back
                    const written = w.out.items.len;
                    const before = try w.a.dupe(Id, w.stack.items);
                    try w.prepare(todo.items, i, names);
                    const cost = std.mem.count(u8, w.out.items[written..], " ");
                    w.out.shrinkRetainingCapacity(written);
                    w.stack.clearRetainingCapacity();
                    try w.stack.appendSlice(w.a, before);
                    if (cost < fewest) {
                        fewest = cost;
                        pick = i;
                    }
                }
            }
            try w.prepare(todo.items, pick, names);
            const s = todo.orderedRemove(pick);
            try w.say(s.word.name);
            w.stack.shrinkRetainingCapacity(w.stack.items.len - s.args.len);
            try w.stack.appendSlice(w.a, s.results);
        }
        try w.finish(names);
    }
};

pub fn toStackSpeak(vm: *Vm) Error!void {
    const name = try vm.nextWordToken();
    const word = vm.lookup(name) orelse {
        vm.err_token = name;
        return error.UnknownWord;
    };
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    var w: Writer = .{ .vm = vm, .a = arena.allocator() };
    try w.run(word);
    const sig = if (word.sig) |s| s.text else "";
    vm.out.print(": {s}{s}{s} {s} ;\n", .{ name, if (sig.len > 0) "  " else "", sig, w.out.items }) catch return error.Failed;
}
