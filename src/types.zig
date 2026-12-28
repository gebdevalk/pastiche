//! Type inference, first stage. A definition is run over types instead of values:
//! the words it calls are followed into their bodies, so a combinator is checked with
//! the quotations it is actually given.
//!
//! It is gradual. A definition is refused only for a mistake it is certain of; where the
//! types cannot be followed (`define`, `pick` with a computed number, branches that leave
//! different stacks, recursion with no way out) the word is left unchecked and runs as
//! it always did. Of what a vector holds only a kind they all share is tracked; what a box or
//! map holds is not.
const std = @import("std");
const vm_mod = @import("vm.zig");
const Vm = vm_mod.Vm;
const Value = vm_mod.Value;
const Word = vm_mod.Word;
const Code = vm_mod.Code;
const records = vm_mod.records;
const sg = @import("signature.zig");
const T = sg.T;

/// what each letter of a signature stands for
const Bindings = [26]?Item;

pub const Kind = enum { num, bool, str, kw, vec, box, map, set, array, buffer, record, word, quot, @"error", ok };

/// What stopped an inference.
const Stop = error{
    /// two types that can never be the same
    Clash,
    /// more than can be followed: not an error
    Unknown,
    /// this path never comes back (`fail`, or the word calling itself)
    Diverge,
    OutOfMemory,
};

/// bounds on following words into words
const max_depth = 64;
const max_steps = 20_000;

const Quot = struct { code: *const Code, curried: []const Item };

/// a value on the abstract stack
const Item = struct {
    ty: u32,
    quot: ?Quot = null,
    /// a number written in the source, for `pick`
    lit: ?i64 = null,
    /// a keyword written in the source, for a field name
    name: ?[]const u8 = null,
    /// which struct it is, when that is known
    of: ?*const records.Type = null,
    /// in a struct literal, which field each value written is
    order: []const Value = &.{},
    /// what every item of a vector is, when that is known
    elem: ?Kind = null,
    /// of a map whose values are `elem`: the kind of its keys
    key: ?Kind = null,
    /// its items, or a map's values, are seen to be of more than one kind: not the same as
    /// not knowing what they are
    mixed: bool = false,
    mixed_keys: bool = false,
    /// what a signature said it is
    decl: ?*const T = null,
};

/// Part of a body: what one side of a branch or one pass of a loop runs.
const Range = struct { code: *const Code, from: usize, to: usize, locals: []?Item, index: bool = false, narrow: ?Narrow = null };

/// In the branch that `name is str` leads to, the local `name` is a str.
const Narrow = struct { slot: u32, kind: Kind, of: ?*const records.Type };

/// What a branch or a loop may run.
const Path = union(enum) { quot: Item, range: Range };

fn localsOf(p: Path) []?Item {
    return switch (p) {
        .quot => &.{},
        .range => |r| r.locals,
    };
}

/// a type variable: bound to another one, or possibly to a kind
/// `rigid` is the letter of a signature this stands for: it may be anything, so nothing
/// may be asked of it.
const Var = struct { parent: u32, kind: ?Kind, rigid: u8 = 0 };

const State = struct {
    stack: std.ArrayList(Item) = .empty,
    /// stack heights at each open `{`
    marks: std.ArrayList(usize) = .empty,
    /// how many of the inputs this path has taken
    used: usize = 0,
};

pub const Effect = struct {
    in: []const ?Kind,
    out: []const ?Kind,
    /// the variable of each, so the same unknown type gets the same letter
    in_vars: []const u32,
    out_vars: []const u32,

    pub fn write(e: Effect, w: *std.Io.Writer) std.Io.Writer.Error!void {
        var names: [26]u32 = undefined;
        var n: usize = 0;
        try w.writeByte('(');
        for (e.in, e.in_vars) |k, v| try writeType(w, k, v, &names, &n);
        try w.writeAll(" --");
        for (e.out, e.out_vars) |k, v| try writeType(w, k, v, &names, &n);
        try w.writeAll(" )");
    }

    fn writeType(w: *std.Io.Writer, k: ?Kind, v: u32, names: *[26]u32, n: *usize) std.Io.Writer.Error!void {
        try w.writeByte(' ');
        if (k) |kind| return w.writeAll(records.typeName(kind));
        const i = std.mem.indexOfScalar(u32, names[0..n.*], v) orelse blk: {
            if (n.* == names.len) return w.writeByte('_');
            names[n.*] = v;
            n.* += 1;
            break :blk n.* - 1;
        };
        try w.writeByte('a' + @as(u8, @intCast(i)));
    }
};

pub const Result = union(enum) {
    effect: Effect,
    /// why it could not be inferred
    unknown: []const u8,
    /// why it cannot work
    clash: []const u8,
    /// it has a signature, and keeps it
    declared: *const sg.Sig,
    /// it never comes back, as one that only fails
    diverges,
};

const Checker = struct {
    vm: *Vm,
    a: std.mem.Allocator,
    vars: std.ArrayList(Var) = .empty,
    inputs: std.ArrayList(Item) = .empty,
    state: State = .{},
    active: std.ArrayList(*const Word) = .empty,
    depth: usize = 0,
    steps: usize = 0,
    why: []const u8 = "",
    /// a loop or a branch ran between brackets, so how much lies there is not known
    loose: bool = false,
    /// the stack holds all there is, as in a body checked against its signature
    closed: bool = false,
    /// only a part of a program is looked at, whose locals may be declared around it
    part: bool = false,
    /// what the letters stand for in the word being checked
    own: Bindings = @splat(null),

    // ---- types ----

    fn fresh(c: *Checker, kind: ?Kind) Stop!u32 {
        const i: u32 = @intCast(c.vars.items.len);
        try c.vars.append(c.a, .{ .parent = i, .kind = kind });
        return i;
    }

    fn item(c: *Checker, kind: ?Kind) Stop!Item {
        return .{ .ty = try c.fresh(kind) };
    }

    fn find(c: *Checker, v: u32) u32 {
        var i = v;
        while (c.vars.items[i].parent != i) i = c.vars.items[i].parent;
        return i;
    }

    fn kindOf(c: *Checker, v: u32) ?Kind {
        return c.vars.items[c.find(v)].kind;
    }

    fn clash(c: *Checker, want: Kind, got: Kind) Stop {
        c.why = try std.fmt.allocPrint(c.a, "expected {s}, found {s}", .{ records.typeName(want), records.typeName(got) });
        return error.Clash;
    }

    fn need(c: *Checker, v: u32, kind: Kind) Stop!void {
        const r = c.find(v);
        if (c.vars.items[r].rigid != 0) {
            c.why = try std.fmt.allocPrint(c.a, "`{c}` may be anything, but the code needs a {s}", .{ c.vars.items[r].rigid, records.typeName(kind) });
            return error.Clash;
        }
        if (c.vars.items[r].kind) |k| {
            if (k != kind) return c.clash(kind, k);
        } else c.vars.items[r].kind = kind;
    }

    /// Any of `these` will do; which one is left open if it is not known.
    fn among(c: *Checker, v: u32, these: []const Kind) Stop!void {
        const k = c.kindOf(v) orelse return;
        for (these) |x| if (k == x) return;
        c.why = try std.fmt.allocPrint(c.a, "expected {s}, found {s}", .{ records.typeName(these[0]), records.typeName(k) });
        return error.Clash;
    }

    /// Either of two kinds will do; which one is left open if it is not known.
    fn oneOf(c: *Checker, v: u32, x: Kind, y: Kind) Stop!void {
        const k = c.kindOf(v) orelse return;
        if (k == x or k == y) return;
        c.why = try std.fmt.allocPrint(c.a, "expected {s} or {s}, found {s}", .{ records.typeName(x), records.typeName(y), records.typeName(k) });
        return error.Clash;
    }

    fn noField(c: *Checker, t: *const records.Type, name: []const u8) Stop {
        c.why = try std.fmt.allocPrint(c.a, "{s} has no field {s}", .{ t.name, name });
        return error.Clash;
    }

    fn unify(c: *Checker, x: u32, y: u32) Stop!void {
        const a = c.find(x);
        const b = c.find(y);
        if (a == b) return;
        const ra = c.vars.items[a].rigid;
        const rb = c.vars.items[b].rigid;
        if (ra != 0 and rb != 0 and ra != rb) {
            c.why = try std.fmt.allocPrint(c.a, "`{c}` and `{c}` need not be alike", .{ ra, rb });
            return error.Clash;
        }
        // the one that stands for a letter stays on top
        if (rb != 0) {
            if (c.vars.items[a].kind) |k| try c.need(b, k);
            c.vars.items[a].parent = b;
            return;
        }
        if (c.vars.items[b].kind) |k| try c.need(a, k);
        c.vars.items[b].parent = a;
    }

    fn giveUp(c: *Checker, why: []const u8) Stop {
        c.why = why;
        return error.Unknown;
    }

    // ---- the abstract stack ----

    fn push(c: *Checker, x: Item) Stop!void {
        try c.state.stack.append(c.a, x);
    }

    /// Below what the word has pushed lie its inputs, found as they are taken. What stands
    /// before an open bracket is out of reach: the bracket would lose as many of its own.
    fn pop(c: *Checker) Stop!Item {
        if (c.state.marks.getLastOrNull()) |mark| if (c.state.stack.items.len <= mark) {
            if (c.loose) return c.giveUp("how many values are between the brackets is not known");
            c.why = below_bracket;
            return error.Clash;
        };
        if (c.state.stack.pop()) |x| return x;
        if (c.closed) {
            c.why = "it takes more than its signature says";
            return error.Clash;
        }
        if (c.state.used == c.inputs.items.len) {
            if (c.inputs.items.len == 64) return c.giveUp("too many inputs");
            try c.inputs.append(c.a, try c.item(null));
        }
        defer c.state.used += 1;
        return c.inputs.items[c.state.used];
    }

    fn popKind(c: *Checker, kind: Kind) Stop!Item {
        const x = try c.pop();
        try c.need(x.ty, kind);
        return x;
    }

    /// `n n -- n` and the like: letters name kinds, `.` is anything
    fn signature(c: *Checker, sig: []const u8) Stop!void {
        const mid = std.mem.indexOf(u8, sig, "--").?;
        var i = mid;
        while (i > 0) {
            i -= 1;
            if (sig[i] == ' ') continue;
            const x = try c.pop();
            if (kindLetter(sig[i])) |k| try c.need(x.ty, k);
        }
        for (sig[mid + 2 ..]) |ch| if (ch != ' ') try c.push(try c.item(kindLetter(ch)));
    }

    // ---- signatures ----

    fn kindOfT(t: *const T) ?Kind {
        return switch (t.*) {
            .any, .variable => null,
            .kind => |k| k,
            .vec => .vec,
            .set => .set,
            .box => .box,
            .map => .map,
            .quot => .quot,
            .record => .record,
        };
    }

    fn shaped(c: *Checker, t: *const T) Stop!Item {
        var x = try c.item(kindOfT(t));
        x.decl = t;
        switch (t.*) {
            .record => |r| x.of = r,
            .vec, .set => |e| x.elem = kindOfT(e),
            else => {},
        }
        return x;
    }

    /// A value of type `t` in the word being checked, whose letters are fixed.
    fn itemOf(c: *Checker, t: *const T) Stop!Item {
        if (t.* != .variable) return c.shaped(t);
        const i = t.variable - 'a';
        if (c.own[i]) |x| return x;
        var x = try c.item(null);
        c.vars.items[x.ty].rigid = t.variable;
        x.decl = t;
        c.own[i] = x;
        return x;
    }

    /// What is in a vector, set or box, if that is known.
    fn elemOf(c: *Checker, x: Item) Stop!?Item {
        if (x.decl) |d| switch (d.*) {
            .vec, .set, .box => |e| return try c.itemOf(e),
            else => {},
        };
        return if (x.elem) |k| try c.item(k) else null;
    }

    fn typeOfItem(c: *Checker, x: Item) Stop!*const T {
        if (x.decl) |d| return d;
        const out = try c.a.create(T);
        out.* = .any;
        if (c.kindOf(x.ty)) |k| out.* = .{ .kind = k };
        if (x.of) |r| out.* = .{ .record = r };
        if (c.kindOf(x.ty) == .vec) if (x.elem) |e| {
            const of = try c.a.create(T);
            of.* = .{ .kind = e };
            out.* = .{ .vec = of };
        };
        return out;
    }

    /// `t` with each letter replaced by what it stands for in `b`.
    fn subst(c: *Checker, t: *const T, b: *const Bindings) Stop!*const T {
        const out = try c.a.create(T);
        switch (t.*) {
            .any, .kind, .record => return t,
            .variable => |v| {
                if (b[v - 'a']) |x| return c.typeOfItem(x);
                out.* = .any;
            },
            .vec => |e| out.* = .{ .vec = try c.subst(e, b) },
            .set => |e| out.* = .{ .set = try c.subst(e, b) },
            .box => |e| out.* = .{ .box = try c.subst(e, b) },
            .map => |kv| out.* = .{ .map = .{ try c.subst(kv[0], b), try c.subst(kv[1], b) } },
            .quot => |s| {
                const sig = try c.a.create(sg.Sig);
                const in = try c.a.alloc(T, s.in.len);
                for (in, s.in) |*n, *o| n.* = (try c.subst(o, b)).*;
                const ret = try c.a.alloc(T, s.out.len);
                for (ret, s.out) |*n, *o| n.* = (try c.subst(o, b)).*;
                sig.* = .{ .in = in, .out = ret };
                out.* = .{ .quot = sig };
            },
        }
        return out;
    }

    /// A value a called word hands over: its letters stand for what `b` says.
    fn give(c: *Checker, t: *const T, b: *Bindings) Stop!Item {
        if (t.* == .variable) {
            const i = t.variable - 'a';
            if (b[i] == null) b[i] = try c.item(null);
            return b[i].?;
        }
        return c.shaped(try c.subst(t, b));
    }

    /// May `x` be handed over where a `t` is wanted?
    fn accept(c: *Checker, x: Item, t: *const T, b: *Bindings) Stop!void {
        switch (t.*) {
            .any => {},
            .variable => |v| {
                const i = v - 'a';
                if (b[i]) |y| {
                    try c.unify(y.ty, x.ty);
                    if (y.decl == null and x.decl != null) b[i] = x;
                } else b[i] = x;
            },
            .kind => |k| try c.need(x.ty, k),
            .record => |r| {
                try c.need(x.ty, .record);
                if (x.of) |of| if (!of.same(r)) {
                    c.why = try std.fmt.allocPrint(c.a, "expected {s}, found {s}", .{ r.name, of.name });
                    return error.Clash;
                };
            },
            .vec => |e| {
                // an array is read as a vector of numbers
                const k = c.kindOf(x.ty);
                if (k == .array or k == .buffer) return c.accept(try c.item(.num), e, b);
                try c.need(x.ty, .vec);
                try c.oneKind(x.mixed, e);
                if (try c.elemOf(x)) |el| try c.accept(el, e, b);
            },
            .set, .box => |e| {
                try c.need(x.ty, kindOfT(t).?);
                try c.oneKind(x.mixed, e);
                if (try c.elemOf(x)) |el| try c.accept(el, e, b);
            },
            .map => |kv| {
                try c.need(x.ty, .map);
                try c.oneKind(x.mixed_keys, kv[0]);
                try c.oneKind(x.mixed, kv[1]);
                if (x.decl) |d| if (d.* == .map) {
                    for (d.map, kv) |have, want| try c.accept(try c.itemOf(have), want, b);
                    return;
                };
                // one written out may go on to hold other things, so it does not say what a
                // letter stands for
                for ([_]?Kind{ x.key, x.elem }, kv) |have, want| {
                    const k = have orelse continue;
                    if (want.* == .variable and b[want.variable - 'a'] == null) continue;
                    try c.accept(try c.item(k), want, b);
                }
            },
            .quot => |s| {
                try c.need(x.ty, .quot);
                if (x.quot != null) return c.checkQuot(x, s, b);
                if (x.decl) |d| if (d.* == .quot) {
                    const have = d.quot;
                    if (have.in.len != s.in.len or have.out.len != s.out.len) {
                        c.why = "the quotation handed over has another signature";
                        return error.Clash;
                    }
                    for (have.in, s.in) |*h, *w| if (h.* != .any) try c.accept(try c.give(w, b), h, b);
                    for (have.out, s.out) |*h, *w| try c.accept(try c.itemOf(h), w, b);
                };
            },
        }
    }

    /// A collection seen to hold more than one kind is not one of `t`, where that names a
    /// type. `any` takes it, and a letter is left to the caller.
    fn oneKind(c: *Checker, mixed: bool, t: *const T) Stop!void {
        if (!mixed or (t.* != .kind and t.* != .record)) return;
        c.why = "it holds values of more than one type";
        return error.Clash;
    }

    /// Are two of every `by`th of `given`, from `from` on, known to differ in kind?
    fn mixes(c: *Checker, given: []const Item, from: usize, by: usize) bool {
        var first: ?Kind = null;
        var i = from;
        while (i < given.len) : (i += by) if (c.kindOf(given[i].ty)) |k| {
            if (first) |f| {
                if (f != k) return true;
            } else first = k;
        };
        return false;
    }

    /// The kind that every `by`th of `given` has, from `from` on; null if they differ.
    fn allOf(c: *Checker, given: []const Item, from: usize, by: usize) ?Kind {
        if (from >= given.len) return null;
        const k = c.kindOf(given[from].ty);
        var i = from + by;
        while (i < given.len) : (i += by) if (c.kindOf(given[i].ty) != k) return null;
        return k;
    }

    /// May `x` be put in a collection whose signature says it holds `t`? A letter is the
    /// caller's to choose, so only what came in under it will do.
    fn putIn(c: *Checker, x: Item, t: *const T) Stop!void {
        if (t.* == .variable) _ = try c.itemOf(t);
        var b = c.own;
        try c.accept(x, t, &b);
    }

    /// Run the quotation `q` on what `s` says it gets, and hold it to what it must leave.
    fn checkQuot(c: *Checker, q: Item, s: *const sg.Sig, b: *Bindings) Stop!void {
        const before = c.state;
        const closed = c.closed;
        defer {
            c.state = before;
            c.closed = closed;
        }
        c.state = .{};
        c.closed = true;
        for (s.in) |*t| try c.push(try c.give(t, b));
        c.apply(q) catch |e| switch (e) {
            error.Clash => {
                c.why = try std.fmt.allocPrint(c.a, "in a quotation: {s}", .{c.why});
                return e;
            },
            error.OutOfMemory, error.Unknown => return e,
            error.Diverge => return,
        };
        if (c.state.stack.items.len != s.out.len) {
            c.why = try std.fmt.allocPrint(c.a, "the quotation should leave {d} values, and leaves {d}", .{ s.out.len, c.state.stack.items.len });
            return error.Clash;
        }
        for (c.state.stack.items, s.out) |x, *t| try c.accept(x, t, b);
    }

    /// Call a word by its signature.
    fn applySig(c: *Checker, s: *const sg.Sig, b: *Bindings) Stop!void {
        const taken = try c.a.alloc(Item, s.in.len);
        var i = taken.len;
        while (i > 0) {
            i -= 1;
            taken[i] = try c.pop();
        }
        for (taken, s.in) |x, *t| try c.accept(x, t, b);
        for (s.out) |*t| try c.push(try c.give(t, b));
    }

    /// Does the body of `w` do what its signature says?
    fn checkDeclared(c: *Checker, w: *Word, s: *const sg.Sig) Stop!void {
        c.closed = true;
        for (s.in) |*t| try c.push(try c.itemOf(t));
        // an output's letter must be the input's
        for (s.out) |*t| if (t.* == .variable) {
            _ = try c.itemOf(t);
        };
        switch (w.impl) {
            .code => |code| try c.runCode(code),
            else => return,
        }
        if (c.state.stack.items.len != s.out.len) {
            c.why = try std.fmt.allocPrint(c.a, "{s} says {d} values are left, and there are {d}", .{ s.text, s.out.len, c.state.stack.items.len });
            return error.Clash;
        }
        var b = c.own;
        for (c.state.stack.items, s.out) |x, *t| try c.accept(x, t, &b);
    }

    /// Under a signature, two ways through may not leave values of two kinds. An error or
    /// `ok` beside a value is how a word that can fail is written.
    fn alike(c: *Checker, x: ?Kind, y: ?Kind) Stop!void {
        const a = x orelse return;
        const b = y orelse return;
        if (!c.closed or a == b or a == .@"error" or b == .@"error" or a == .ok or b == .ok) return;
        c.why = try std.fmt.allocPrint(c.a, "one way leaves {s}, another {s}", .{ records.typeName(a), records.typeName(b) });
        return error.Clash;
    }

    // ---- `match` ----

    /// The union whose variants the arms name, when the value itself does not say.
    fn unionOf(c: *Checker, m: *const vm_mod.Match) ?*const records.Type {
        var found: ?*const records.Type = null;
        var it = c.vm.structs.valueIterator();
        next: while (it.next()) |t| {
            if (!t.*.is_union) continue;
            for (m.arms) |a| if (t.*.find(a.name) == null) continue :next;
            if (found != null) return null;
            found = t.*;
        }
        return found;
    }

    /// Each arm is a way through; they must end alike.
    fn match(c: *Checker, m: *const vm_mod.Match, code: *const Code, at: usize, locals: []?Item) Stop!void {
        const x = try c.popKind(.record);
        const t = x.of orelse c.unionOf(m) orelse return c.giveUp("`match` on a union that is not known");
        if (!t.is_union) {
            c.why = try std.fmt.allocPrint(c.a, "match: {s} is no union", .{t.name});
            return error.Clash;
        }
        for (m.arms) |a| if (t.find(a.name) == null) {
            c.why = try std.fmt.allocPrint(c.a, "match: {s} has no variant {s}", .{ t.name, a.name });
            return error.Clash;
        };
        if (m.other == null) for (t.fields) |f| {
            for (m.arms) |a| {
                if (a.name.ptr == f.ptr) break;
            } else {
                c.why = try std.fmt.allocPrint(c.a, "match: no arm for {s}.{s}", .{ t.name, f });
                return error.Clash;
            }
        };

        // where each way starts; the variant it is for, or none for `else`
        const Way = struct { at: usize, variant: ?usize, bound: bool };
        var ways: std.ArrayList(Way) = .empty;
        for (m.arms) |a| try ways.append(c.a, .{ .at = a.at, .variant = t.find(a.name), .bound = a.bound });
        if (m.other) |o| try ways.append(c.a, .{ .at = o, .variant = null, .bound = false });

        const before, const vars = try c.save();
        const had = try c.a.dupe(?Item, locals);
        var ends: std.ArrayList(State) = .empty;
        for (ways.items) |way| {
            c.unbind(vars);
            c.state = .{
                .stack = try before.stack.clone(c.a),
                .marks = try before.marks.clone(c.a),
                .used = before.used,
            };
            @memcpy(locals, had);
            // an arm runs up to the jump before the next one
            var end: usize = m.end;
            for (ways.items) |o| if (o.at > way.at and o.at - 1 < end) {
                end = o.at - 1;
            };
            if (way.variant) |v| {
                const kind = t.kinds[v];
                if (way.bound and kind == .none) {
                    c.why = try std.fmt.allocPrint(c.a, "match: {s}.{s} has no value to name", .{ t.name, t.fields[v] });
                    return error.Clash;
                }
                if (kind != .none) {
                    var value = try c.item(fieldKind(kind));
                    if (kind == .record) value.of = t.of[v] orelse t;
                    try c.push(value);
                }
            } else try c.push(x);
            c.runRange(.{ .code = code, .from = at + way.at, .to = at + end, .locals = locals }) catch |e| switch (e) {
                error.Diverge => continue,
                else => return e,
            };
            for (locals) |l| try c.push(l orelse try c.item(null));
            try ends.append(c.a, c.state);
        }
        c.unbind(vars);
        if (ends.items.len == 0) return error.Diverge;
        var used: usize = 0;
        for (ends.items) |e| used = @max(used, e.used);
        for (ends.items) |*e| try c.level(e, used);
        const out = ends.items[0];
        for (ends.items[1..]) |e| {
            if (e.stack.items.len != out.stack.items.len) {
                c.why = "match: its arms leave different numbers of values";
                return error.Clash;
            }
            for (out.stack.items, e.stack.items) |*p, q| {
                if (c.find(p.ty) == c.find(q.ty)) continue;
                const k = c.kindOf(q.ty);
                try c.alike(c.kindOf(p.ty), k);
                p.* = .{
                    .ty = try c.fresh(if (c.kindOf(p.ty) == k) k else null),
                    .of = if (p.of == q.of) p.of else null,
                };
            }
        }
        c.state = out;
        c.takeLocals(locals);
    }

    // ---- running code ----

    fn literal(c: *Checker, v: Value) Stop!Item {
        return switch (v) {
            .int => |n| .{ .ty = try c.fresh(.num), .lit = n },
            .rat, .float => c.item(.num),
            .boolean => c.item(.bool),
            .str => c.item(.str),
            .kw => |k| .{ .ty = try c.fresh(.kw), .name = k },
            .@"error" => c.item(.@"error"),
            // `lit` is the variant, for a union
            .record => |r| .{ .ty = try c.fresh(.record), .of = r.type, .lit = r.tag, .order = r.values },
            .vec => |x| blk: {
                var elem: ?Kind = null;
                for (0..x.len) |i| {
                    const k = valueKind(x.get(i)) orelse break :blk try c.item(.vec);
                    if (i != 0 and elem != k) break :blk .{ .ty = try c.fresh(.vec), .mixed = true };
                    elem = k;
                }
                break :blk .{ .ty = try c.fresh(.vec), .elem = elem };
            },
            .box => c.item(.box),
            .list, .lazy => c.item(.vec),
            .map, .sorted_map => c.item(.map),
            .set, .sorted_set => c.item(.set),
            .array => c.item(.array),
            .buffer => c.item(.buffer),
            .word => c.item(.word),
            // nil stands for "none" of anything
            .nil => c.item(null),
            .ok => c.item(.ok),
            .quot => |q| blk: {
                const curried = try c.a.alloc(Item, q.curried.len);
                for (curried, q.curried) |*x, y| x.* = try c.literal(y);
                break :blk .{ .ty = try c.fresh(.quot), .quot = .{ .code = q.code, .curried = curried } };
            },
        };
    }

    fn runCode(c: *Checker, code: *const Code) Stop!void {
        if (c.depth == max_depth) return c.giveUp("nested too deeply to follow");
        c.depth += 1;
        defer c.depth -= 1;
        const locals = try c.a.alloc(?Item, code.nslots);
        @memset(locals, null);
        try c.runRange(.{ .code = code, .from = 0, .to = code.ops.len, .locals = locals });
    }

    fn runRange(c: *Checker, r: Range) Stop!void {
        const code = r.code;
        const locals = r.locals;
        var at = r.from;
        while (at < r.to) {
            const op = code.ops[at];
            at += 1;
            c.steps += 1;
            if (c.steps > max_steps) return c.giveUp("too much to follow");
            switch (op) {
                .push => |v| try c.push(try c.literal(v)),
                // what follows is the way without an error
                .@"try" => {
                    const x = try c.pop();
                    if (c.kindOf(x.ty) == .@"error") return error.Diverge;
                    if (c.kindOf(x.ty) != .ok) try c.push(x);
                },
                .local_get => |i| {
                    if (i >= locals.len and !c.part) return c.giveUp("a local from outside");
                    try c.push((if (i < locals.len) locals[i] else null) orelse try c.item(null));
                },
                .local_set => |i| {
                    if (i >= locals.len and !c.part) return c.giveUp("a local from outside");
                    const x = try c.pop();
                    if (i < locals.len) locals[i] = x;
                },
                .call => |w| try c.callWord(w),
                .match => |m| {
                    try c.match(m, code, at, locals);
                    at += m.end;
                },
                // over what the other side of a branch does, which has its own stretch
                .jump, .back, .for_back => {},
                .branch => |x| {
                    _ = try c.popKind(.bool);
                    try c.branch(
                        .{ .range = .{ .code = code, .from = at, .to = at + x.to, .locals = locals, .narrow = c.narrowing(r, at - 1) } },
                        .{ .range = .{ .code = code, .from = at + x.to, .to = at + x.end, .locals = locals } },
                    );
                    at += x.end;
                },
                .loop_top => |x| {
                    // the test, its branch, the body and the way back
                    const test_end = at + x.branch;
                    try c.loop(
                        .{ .range = .{ .code = code, .from = at, .to = test_end, .locals = locals } },
                        .{ .range = .{ .code = code, .from = test_end + 1, .to = at + x.end, .locals = locals } },
                    );
                    at += x.end;
                },
                .for_start => |x| {
                    if (x.stepped) _ = try c.popKind(.num);
                    _ = try c.popKind(.num);
                    _ = try c.popKind(.num);
                },
                .for_next => |x| {
                    try c.loop(null, .{ .range = .{ .code = code, .from = at, .to = at + x.exit, .locals = locals, .index = true } });
                    at += x.exit;
                },
            }
        }
    }

    fn partOf(c: *Checker, code: *const Code, room: ?usize) Stop!void {
        if (room) |n| {
            try c.state.marks.append(c.a, 0);
            for (0..n) |_| try c.push(try c.item(null));
        }
        try c.runCode(code);
    }

    /// What the branch at `at` says about a local of which nothing is known: it follows
    /// `name is Type`.
    fn narrowing(c: *Checker, r: Range, at: usize) ?Narrow {
        if (at < r.from + 3) return null;
        const tested = r.code.ops[at - 3 .. at];
        if (tested[0] != .local_get or tested[1] != .push or tested[1].push != .kw or tested[2] != .call) return null;
        if (c.vm.kernel.words.get("is-type?") != tested[2].call) return null;
        const slot = tested[0].local_get;
        if (slot >= r.locals.len) return null;
        const have = r.locals[slot] orelse return null;
        if (c.kindOf(have.ty) != null) return null;
        const name = tested[1].push.kw;
        if (c.vm.structs.get(name)) |t| return .{ .slot = slot, .kind = .record, .of = t };
        const written = @import("prims.zig").kindWritten(name) orelse return null;
        return .{ .slot = slot, .kind = fieldKind(written) orelse return null, .of = null };
    }

    fn follow(c: *Checker, p: Path) Stop!void {
        switch (p) {
            .quot => |q| try c.apply(q),
            .range => |r| {
                // a `for` hands its body the index
                if (r.index) try c.push(try c.item(.num));
                const n = r.narrow orelse return c.runRange(r);
                const before = r.locals[n.slot];
                const own: Item = .{ .ty = try c.fresh(n.kind), .of = n.of };
                r.locals[n.slot] = own;
                try c.runRange(r);
                // unless the branch gave the name something else
                if (r.locals[n.slot]) |x| if (x.ty == own.ty) {
                    r.locals[n.slot] = before;
                };
            },
        }
    }

    fn apply(c: *Checker, q: Item) Stop!void {
        try c.need(q.ty, .quot);
        const known = q.quot orelse {
            if (q.decl) |d| if (d.* == .quot) {
                var b = c.own;
                return c.applySig(d.quot, &b);
            };
            return c.giveUp("it runs a quotation that is not known here");
        };
        for (known.curried) |x| try c.push(x);
        try c.runCode(known.code);
    }

    fn callWord(c: *Checker, w: *Word) Stop!void {
        if (w.sig) |s| {
            var b: Bindings = @splat(null);
            return c.applySig(s, &b);
        }
        for (c.active.items) |x| if (x == w) return error.Diverge;
        switch (w.impl) {
            .prim => return c.primitive(w),
            .code => |code| {
                try c.active.append(c.a, w);
                defer _ = c.active.pop();
                try c.runCode(code);
            },
            .closure => |cl| {
                try c.active.append(c.a, w);
                defer _ = c.active.pop();
                for (cl.curried) |v| try c.push(try c.literal(v));
                try c.runCode(cl.code);
            },
            .undefined, .immediate => return c.giveUp("it calls a word that is not defined yet"),
        }
    }

    // ---- branches and loops ----

    fn save(c: *Checker) Stop!struct { State, []Var } {
        return .{ .{
            .stack = try c.state.stack.clone(c.a),
            .marks = try c.state.marks.clone(c.a),
            .used = c.state.used,
        }, try c.a.dupe(Var, c.vars.items) };
    }

    /// Back to the bindings of `vars`; variables made since stay.
    fn unbind(c: *Checker, vars: []const Var) void {
        @memcpy(c.vars.items[0..vars.len], vars);
        // an input first met on one path is as free on the next
        for (c.inputs.items) |x| if (x.ty >= vars.len) {
            c.vars.items[x.ty] = .{ .parent = x.ty, .kind = null };
        };
    }

    fn isInput(c: *const Checker, v: u32) bool {
        for (c.inputs.items) |x| if (x.ty == v) return true;
        return false;
    }

    /// Give a path that took fewer inputs the ones another path took.
    fn level(c: *Checker, s: *State, used: usize) Stop!void {
        while (s.used < used) : (s.used += 1) try s.stack.insert(c.a, 0, c.inputs.items[s.used]);
    }

    /// Either branch may run: only what both agree on holds afterwards. A branch that
    /// cannot work is taken to be one that is never taken; if neither can, it is an error.
    fn branch(c: *Checker, then: Path, other: Path) Stop!void {
        const before, const vars = try c.save();
        // each way starts with the same locals, and what they end with is merged as the
        // stack is: they ride on top of it
        const locals = localsOf(then);
        const had = try c.a.dupe(?Item, locals);
        var ends: [2]?State = .{ null, null };
        var bound: [2][]Var = undefined;
        var failed: ?Stop = null;
        var why: []const u8 = "";
        for ([_]Path{ then, other }, 0..) |p, i| {
            c.unbind(vars);
            c.state = .{
                .stack = try before.stack.clone(c.a),
                .marks = try before.marks.clone(c.a),
                .used = before.used,
            };
            @memcpy(locals, had);
            if (c.follow(p)) {
                for (locals) |x| try c.push(x orelse try c.item(null));
                ends[i] = c.state;
                bound[i] = try c.a.dupe(Var, c.vars.items);
            } else |e| switch (e) {
                error.Clash => {
                    // the test says what the value is: this is no branch never taken
                    if (p == .range and p.range.narrow != null) return e;
                    failed = e;
                    why = c.why;
                },
                error.Diverge => if (failed == null) {
                    failed = e;
                },
                else => return e,
            }
        }
        c.unbind(vars);
        if (ends[0] == null and ends[1] == null) {
            c.why = why;
            return failed.?;
        }
        // one way only
        for (0..2) |i| if (ends[i] == null) {
            const o = 1 - i;
            @memcpy(c.vars.items[0..bound[o].len], bound[o]);
            c.state = ends[o].?;
            return c.takeLocals(locals);
        };
        var x = ends[0].?;
        var y = ends[1].?;
        const used = @max(x.used, y.used);
        try c.level(&x, used);
        try c.level(&y, used);
        if (x.stack.items.len != y.stack.items.len) return c.giveUp("its branches leave different numbers of values");
        if (x.marks.items.len != y.marks.items.len)
            return c.giveUp("its branches leave `{` differently");
        // what both branches bound a variable to
        for (c.vars.items, 0..) |*v, i| {
            if ((i >= vars.len and !c.isInput(@intCast(i))) or v.parent != i or v.kind != null) continue;
            const k = kindIn(bound[0], @intCast(i)) orelse continue;
            if (kindIn(bound[1], @intCast(i)) == k) v.kind = k;
        }
        for (x.stack.items, y.stack.items) |*p, q| {
            const same = c.find(p.ty) == c.find(q.ty);
            if (p.elem != q.elem) p.elem = null;
            if (p.key != q.key) p.key = null;
            if (p.lit != q.lit) p.lit = null;
            if (same and sameQuot(p.*, q)) continue;
            const kp = kindIn(bound[0], p.ty);
            const kq = kindIn(bound[1], q.ty);
            try c.alike(kp, kq);
            p.* = .{
                .ty = if (same) p.ty else try c.fresh(if (kp == kq) kp else null),
                .quot = if (sameQuot(p.*, q)) p.quot else null,
                .elem = p.elem,
                .key = p.key,
                .mixed = p.mixed or q.mixed,
                .mixed_keys = p.mixed_keys or q.mixed_keys,
                .decl = if (same) p.decl else null,
            };
        }
        c.state = x;
        c.takeLocals(locals);
    }

    fn takeLocals(c: *Checker, locals: []?Item) void {
        var i = locals.len;
        while (i > 0) {
            i -= 1;
            locals[i] = c.state.stack.pop();
        }
    }

    /// One pass of a loop body, which must leave the stack as high as it found it. It
    /// may run no times at all, so what it binds is forgotten.
    fn pass(c: *Checker, p: Path, gives: usize) Stop!void {
        const height = c.state.stack.items.len;
        const used = c.state.used;
        try c.follow(p);
        const taken = c.state.used - used;
        // between brackets the count does not matter: they collect what there is
        if (c.state.marks.items.len != 0 and c.state.stack.items.len > height + taken + gives) {
            c.state.stack.shrinkRetainingCapacity(height + taken + gives);
            c.loose = true;
        }
        if (c.state.stack.items.len != height + taken + gives)
            return c.giveUp("a loop body changes how many values there are");
    }

    /// `test`, if there is one, leaves the flag that says whether to run `body` again.
    fn loop(c: *Checker, condition: ?Path, body: Path) Stop!void {
        const before, const vars = try c.save();
        const locals = localsOf(body);
        const had = try c.a.dupe(?Item, locals);
        if (condition) |t| {
            try c.pass(t, 1);
            _ = try c.popKind(.bool);
        }
        try c.pass(body, 0);
        const after = c.state;
        const stack_kinds = try c.kinds(after.stack.items);
        var local_kinds: std.ArrayList(?Kind) = .empty;
        for (locals) |x| try local_kinds.append(c.a, if (x) |item_| c.kindOf(item_.ty) else null);
        c.unbind(vars);
        c.state = before;
        try c.level(&c.state, after.used);
        try c.forget(c.state.stack.items, after.stack.items, stack_kinds);
        for (locals, had, local_kinds.items) |*x, was, k| {
            const now = x.* orelse continue;
            var first = [_]Item{was orelse try c.item(null)};
            try c.forget(&first, &.{now}, &.{k});
            x.* = first[0];
        }
    }

    fn kinds(c: *Checker, items: []const Item) Stop![]?Kind {
        const out = try c.a.alloc(?Kind, items.len);
        for (out, items) |*k, x| k.* = c.kindOf(x.ty);
        return out;
    }

    /// A slot the loop body put something else in is only known by a kind both share.
    fn forget(c: *Checker, before: []Item, after: []const Item, after_kinds: []const ?Kind) Stop!void {
        const n = @min(before.len, after.len);
        for (before[0..n], after[0..n], after_kinds[0..n]) |*p, q, k| {
            if (p.elem != q.elem) p.elem = null;
            if (p.key != q.key) p.key = null;
            if (p.lit != q.lit) p.lit = null;
            if (p.ty == q.ty) continue;
            const same = k != null and c.kindOf(p.ty) == k;
            p.* = .{
                .ty = if (same) p.ty else try c.fresh(null),
                .of = if (p.of == q.of) p.of else null,
                .elem = p.elem,
                .key = p.key,
            };
        }
    }

    // ---- quotations that run later ----

    /// Run `q` to see whether it can work, on a stack of its own or on what is here with
    /// `top` pushed, then forget what that did. Only a certain mistake is reported.
    fn trial(c: *Checker, q: Item, top: ?Item, alone: bool) Stop!?Item {
        const before, const vars = try c.save();
        const inputs = c.inputs.items.len;
        defer {
            c.unbind(vars);
            c.inputs.shrinkRetainingCapacity(inputs);
            c.state = before;
        }
        if (alone) c.state = .{ .used = before.used } else c.state = .{
            .stack = try before.stack.clone(c.a),
            .marks = try before.marks.clone(c.a),
            .used = before.used,
        };
        if (top) |x| try c.push(x);
        c.apply(q) catch |e| switch (e) {
            error.Clash, error.Unknown, error.OutOfMemory => return e,
            error.Diverge => return null,
        };
        if (alone and c.state.used != before.used) {
            c.why = "a task starts with an empty stack";
            return error.Clash;
        }
        return c.state.stack.getLastOrNull();
    }

    // ---- primitives ----

    fn primitive(c: *Checker, w: *Word) Stop!void {
        const name = w.name;
        if (c.vm.kernel.words.get(name) != w) {
            if (c.vm.vocabs.get("math")) |m| if (m.words.get(name) == w)
                return c.signature(math_sigs.get(name) orelse "n -- n");
            return c.giveUp("it calls a primitive with no known type");
        }
        // a box that a signature described
        if (std.mem.eql(u8, name, "@")) if (c.state.stack.getLastOrNull()) |top| if (top.decl) |d| if (d.* == .box) {
            _ = try c.pop();
            return c.push(try c.itemOf(d.box));
        };
        if (sigs.get(name)) |s| return c.signature(s);
        const op = ops.get(name) orelse return c.giveUp(try std.fmt.allocPrint(c.a, "`{s}` cannot be typed", .{name}));
        switch (op) {
            .dup => {
                const x = try c.pop();
                try c.push(x);
                try c.push(x);
            },
            .drop => _ = try c.pop(),
            .swap => {
                const b = try c.pop();
                const a = try c.pop();
                try c.push(b);
                try c.push(a);
            },
            .over => {
                const b = try c.pop();
                const a = try c.pop();
                try c.push(a);
                try c.push(b);
                try c.push(a);
            },
            .pick => {
                const n = (try c.popKind(.num)).lit orelse return c.giveUp("`pick` with a computed number");
                if (n < 0 or n > 32) return c.giveUp("`pick` too far down");
                var held: [33]Item = undefined;
                const count: usize = @intCast(n + 1);
                for (held[0..count]) |*x| x.* = try c.pop();
                var i = count;
                while (i > 0) {
                    i -= 1;
                    try c.push(held[i]);
                }
                try c.push(held[count - 1]);
            },
            // both sides alike
            .compare => {
                const b = try c.pop();
                const a = try c.pop();
                try c.unify(a.ty, b.ty);
                try c.push(try c.item(.bool));
            },
            .logic => {
                const b = try c.pop();
                const a = try c.pop();
                try c.unify(a.ty, b.ty);
                try c.push(.{ .ty = a.ty });
            },
            .same_type => {
                const x = try c.pop();
                try c.push(.{ .ty = x.ty });
            },
            .call => try c.apply(try c.pop()),
            .curry => {
                const q = try c.popKind(.quot);
                const x = try c.pop();
                var out = try c.item(.quot);
                if (q.quot) |known| {
                    const curried = try c.a.alloc(Item, known.curried.len + 1);
                    curried[0] = x;
                    @memcpy(curried[1..], known.curried);
                    out.quot = .{ .code = known.code, .curried = curried };
                }
                try c.push(out);
            },
            .open => try c.state.marks.append(c.a, c.state.stack.items.len),
            .one => {
                const mark = c.state.marks.pop() orelse return c.giveUp("a field without its mark");
                if (c.state.stack.items.len != mark + 1) {
                    if (c.loose) return c.giveUp("how many values a field is given is not known");
                    c.why = "a named field takes one value";
                    return error.Clash;
                }
            },
            .close_array, .close_buffer => {
                _ = try c.popKind(.kw);
                const mark = c.state.marks.pop() orelse return c.giveUp("`]` without its `[`");
                if (mark > c.state.stack.items.len) return c.giveUp("an array takes from below its `[`");
                if (!c.loose) for (c.state.stack.items[mark..]) |x| try c.need(x.ty, .num);
                c.state.stack.shrinkRetainingCapacity(mark);
                try c.push(try c.item(if (op == .close_array) .array else .buffer));
            },
            .get => {
                const key = try c.pop();
                const coll = try c.pop();
                try c.among(coll.ty, &.{ .vec, .array, .buffer, .map, .record });
                if (coll.decl) |d| switch (d.*) {
                    .vec => |e| {
                        try c.need(key.ty, .num);
                        return c.push(try c.itemOf(e));
                    },
                    .map => |kv| {
                        var b = c.own;
                        try c.accept(key, kv[0], &b);
                        return c.push(try c.itemOf(kv[1]));
                    },
                    else => {},
                };
                var kind: ?Kind = null;
                if (c.kindOf(coll.ty)) |k| switch (k) {
                    .vec, .array, .buffer => {
                        try c.need(key.ty, .num);
                        kind = if (k == .vec) coll.elem else .num;
                    },
                    else => {},
                };
                if (coll.of) |t| if (key.name) |n| {
                    const i = t.find(n) orelse return c.noField(t, n);
                    kind = fieldKind(t.kinds[i]);
                };
                try c.push(try c.item(kind));
            },
            .remove => {
                const x = try c.pop();
                const coll = try c.pop();
                try c.among(coll.ty, &.{ .vec, .set, .map });
                _ = x;
                try c.push(.{ .ty = coll.ty, .elem = coll.elem, .decl = coll.decl });
            },
            .concat => {
                const b = try c.pop();
                const a = try c.pop();
                // two of a kind
                try c.unify(a.ty, b.ty);
                try c.among(a.ty, &.{ .str, .vec, .array, .map, .set });
                // an empty literal is what it is joined to
                const vec = c.kindOf(a.ty) == .vec;
                if (vec and a.lit == 0) return c.push(b);
                if (vec and b.lit == 0) return c.push(a);
                // what a signature says the first holds, the two joined still hold
                if (a.decl) |d| {
                    switch (d.*) {
                        .vec, .set => |e| if (try c.elemOf(b)) |x| try c.putIn(x, e),
                        .map => |kv| {
                            for (kv) |t| if (t.* == .variable) {
                                _ = try c.itemOf(t);
                            };
                            var own = c.own;
                            try c.accept(b, d, &own);
                        },
                        else => {},
                    }
                    return c.push(.{ .ty = a.ty, .elem = a.elem, .key = a.key, .decl = d });
                }
                try c.push(.{
                    .ty = a.ty,
                    .elem = if (a.elem == b.elem) a.elem else null,
                    .key = if (a.key == b.key) a.key else null,
                });
            },
            .skip => {
                _ = try c.popKind(.num);
                const v = try c.pop();
                try c.among(v.ty, &.{ .vec, .array });
                try c.push(.{ .ty = v.ty, .elem = v.elem, .decl = v.decl });
            },
            .close, .close_map, .close_set => {
                const mark = c.state.marks.pop() orelse return c.giveUp("`}` without its `{`");
                if (mark > c.state.stack.items.len) return c.giveUp("an array takes from below its `{`");
                var out = try c.item(switch (op) {
                    .close => .vec,
                    .close_set => .set,
                    else => .map,
                });
                const given = c.state.stack.items[mark..];
                if (op == .close and !c.loose) {
                    // `lit` 0 says it is empty, so `add` decides what it holds
                    if (given.len == 0) out.lit = 0;
                    for (given, 0..) |x, i| {
                        const k = c.kindOf(x.ty);
                        if (i != 0 and k != out.elem) {
                            out.elem = null;
                            break;
                        }
                        out.elem = k;
                    }
                }
                if (op == .close and !c.loose) out.mixed = c.mixes(given, 0, 1);
                if (op == .close_set and !c.loose) {
                    out.elem = c.allOf(given, 0, 1);
                    out.mixed = c.mixes(given, 0, 1);
                }
                if (op == .close_map and !c.loose) {
                    out.mixed_keys = c.mixes(given, 0, 2);
                    out.mixed = c.mixes(given, 1, 2);
                    out.key = c.allOf(given, 0, 2);
                    out.elem = c.allOf(given, 1, 2);
                }
                c.state.stack.shrinkRetainingCapacity(mark);
                try c.push(out);
            },
            .drop_at => {
                const key = try c.pop();
                const coll = try c.pop();
                try c.among(coll.ty, &.{ .vec, .set, .map });
                if (c.kindOf(coll.ty) == .vec) try c.need(key.ty, .num);
                try c.push(.{ .ty = coll.ty, .elem = coll.elem, .decl = coll.decl });
            },
            // of a quotation that leaves a collection, or of a collection
            .lazy => {
                const x = try c.pop();
                if (c.kindOf(x.ty) == .quot) {
                    if (x.quot != null) {
                        const depth = c.state.stack.items.len;
                        try c.apply(x);
                        if (c.state.stack.items.len != depth + 1) {
                            c.why = "the quotation of lazy-seq leaves one collection";
                            return error.Clash;
                        }
                        const y = try c.pop();
                        const k = c.kindOf(y.ty);
                        if (k == .vec) return c.push(y);
                        if (k) |other| if (other != .set and other != .array) {
                            c.why = try std.fmt.allocPrint(c.a, "the quotation of lazy-seq leaves {s}", .{records.typeName(other)});
                            return error.Clash;
                        };
                        return c.push(try c.item(.vec));
                    }
                } else if (c.kindOf(x.ty)) |k| switch (k) {
                    .vec => return c.push(x),
                    .set, .array => {},
                    else => {
                        c.why = try std.fmt.allocPrint(c.a, "lazy-seq is given {s}", .{records.typeName(k)});
                        return error.Clash;
                    },
                };
                try c.push(try c.item(.vec));
            },
            // part of a sorted map or set, or the key at one end
            .within, .edge => {
                const key = if (op == .within) try c.pop() else null;
                const coll = try c.pop();
                try c.among(coll.ty, &.{ .map, .set });
                const held: ?*const T = if (coll.decl) |d| switch (d.*) {
                    .set => |e| e,
                    .map => |kv| kv[0],
                    else => null,
                } else null;
                const kind = if (c.kindOf(coll.ty) == .map) coll.key else coll.elem;
                const k = if (held) |t| try c.itemOf(t) else try c.item(kind);
                if (key) |x| {
                    try c.unify(x.ty, k.ty);
                    try c.push(coll);
                } else try c.push(k);
            },
            .assoc, .store => {
                // `set` takes the value before the key, and buffers too
                const top = try c.pop();
                const under = try c.pop();
                const key = if (op == .store) top else under;
                const value = if (op == .store) under else top;
                const coll = try c.pop();
                if (c.kindOf(coll.ty)) |k| if (k != .vec and k != .map and k != .record and k != .array and !(op == .store and k == .buffer)) {
                    c.why = try std.fmt.allocPrint(c.a, "expected Vec, Map or a struct, found {s}", .{records.typeName(k)});
                    return error.Clash;
                };
                if (coll.of) |t| if (key.name) |n| {
                    const i = t.find(n) orelse return c.noField(t, n);
                    if (fieldKind(t.kinds[i])) |kind| try c.need(value.ty, kind);
                };
                var elem: ?Kind = null;
                if (c.kindOf(coll.ty)) |k| switch (k) {
                    .vec => {
                        try c.need(key.ty, .num);
                        // a value of another kind leaves a vector of mixed items
                        if (coll.elem == c.kindOf(value.ty)) elem = coll.elem;
                    },
                    .array, .buffer => {
                        try c.need(key.ty, .num);
                        try c.need(value.ty, .num);
                    },
                    else => {},
                };
                // what a signature says it holds, it still holds
                if (coll.decl) |d| switch (d.*) {
                    .vec => |e| {
                        try c.putIn(value, e);
                        elem = coll.elem;
                    },
                    .map => |kv| {
                        try c.putIn(key, kv[0]);
                        try c.putIn(value, kv[1]);
                    },
                    else => {},
                };
                // the same kind as the one it was made from
                try c.push(.{ .ty = coll.ty, .elem = elem, .of = coll.of, .decl = coll.decl });
            },
            .make => {
                const template = try c.pop();
                const t = template.of orelse return c.giveUp("a struct not named in the source");
                const mark = c.state.marks.pop() orelse return c.giveUp("`}` without its `{`");
                if (mark > c.state.stack.items.len) return c.giveUp("a struct takes from below its `{`");
                const given = c.state.stack.items[mark..];
                const named = template.order.len > 0 or given.len == 0;
                const wanted = if (named) template.order.len else t.fields.len;
                if (given.len != wanted) {
                    if (c.loose) return c.giveUp("how many fields are given is not known");
                    c.why = try std.fmt.allocPrint(c.a, "{s} has {d} fields, given {d}", .{ t.name, t.fields.len, given.len });
                    return error.Clash;
                }
                for (given, 0..) |x, i| {
                    const at: usize = if (named) @intCast(template.order[i].int) else i;
                    if (fieldKind(t.kinds[at])) |kind| try c.need(x.ty, kind);
                }
                c.state.stack.shrinkRetainingCapacity(mark);
                var out = try c.item(.record);
                out.of = t;
                try c.push(out);
            },
            .field => {
                const field = (try c.pop()).name orelse return c.giveUp("a field not named in the source");
                const r = try c.popKind(.record);
                var kind: ?Kind = null;
                if (r.of) |t| {
                    const i = t.find(field) orelse return c.noField(t, field);
                    kind = fieldKind(t.kinds[i]);
                }
                try c.push(try c.item(kind));
            },
            .catch_ => {
                const handler = try c.popKind(.quot);
                const x = try c.pop();
                // the handler gets an error, whether or not one is ever there
                if (handler.quot != null) _ = try c.trial(handler, try c.item(.@"error"), false);
                // `ok` is dropped; an error's place is taken by what the handler gives
                if (c.kindOf(x.ty) != .ok) try c.push(try c.item(null));
            },
            .spawn => {
                const task = try c.popKind(.quot);
                if (task.quot != null) _ = try c.trial(task, null, true);
            },
            .thread => {
                const task = try c.popKind(.quot);
                if (task.quot != null) _ = try c.trial(task, null, true);
                try c.push(try c.item(.num));
            },
            .add => {
                const x = try c.pop();
                // a vector or a set; which one is left open if it is not known
                const v = try c.pop();
                try c.oneOf(v.ty, .vec, .set);
                if (v.decl) |d| switch (d.*) {
                    .vec, .set => |e| {
                        try c.putIn(x, e);
                        return c.push(v);
                    },
                    else => {},
                };
                const k = c.kindOf(x.ty);
                const mixed = v.mixed or (v.elem != null and k != null and v.elem != k);
                if (c.kindOf(v.ty) != .vec) return c.push(.{ .ty = v.ty, .mixed = mixed });
                // an empty literal takes the kind of what is put in it
                var out: Item = .{ .ty = v.ty, .elem = if (v.elem == k or v.lit == 0) k else null, .mixed = mixed };
                if (v.lit == 0) if (x.decl) |d| {
                    const t = try c.a.create(T);
                    t.* = .{ .vec = d };
                    out.decl = t;
                };
                try c.push(out);
            },
            .pop_last => {
                const v = try c.popKind(.vec);
                try c.push(.{ .ty = v.ty, .elem = v.elem, .decl = v.decl });
                try c.push((try c.elemOf(v)) orelse try c.item(null));
            },
            .variant => {
                const of = try c.pop();
                const t = of.of orelse return c.giveUp("a union not named in the source");
                const kind = t.kinds[@intCast(of.lit orelse return c.giveUp("a variant not named in the source"))];
                if (kind != .none) {
                    const x = try c.pop();
                    if (fieldKind(kind)) |k| try c.need(x.ty, k);
                }
                var out = try c.item(.record);
                out.of = t;
                try c.push(out);
            },
            .fail => {
                _ = try c.popKind(.str);
                return error.Diverge;
            },
        }
    }
};

fn valueKind(v: Value) ?Kind {
    return switch (v) {
        .int, .rat, .float => .num,
        .boolean => .bool,
        .str => .str,
        .kw => .kw,
        .vec, .list, .lazy => .vec,
        .map, .sorted_map => .map,
        .set, .sorted_set => .set,
        .array => .array,
        .buffer => .buffer,
        .@"error" => .@"error",
        else => null,
    };
}

fn fieldKind(k: records.FieldKind) ?Kind {
    return switch (k) {
        .num, .i8, .i16, .i32, .i64, .u4, .u7, .u8, .u16, .u32, .u64, .f32, .f64, .r32, .r64, .r128 => .num,
        .bool => .bool,
        .str => .str,
        .kw => .kw,
        .vec, .list, .lazy => .vec,
        .map, .sorted_map => .map,
        .set, .sorted_set => .set,
        .array => .array,
        .buffer => .buffer,
        .quot => .quot,
        .box => .box,
        .@"error" => .@"error",
        .record => .record,
        .any, .none => null,
    };
}

fn kindIn(vars: []const Var, v: u32) ?Kind {
    // a variable made after the copy has no binding in it
    if (v >= vars.len) return null;
    var i = v;
    while (vars[i].parent != i) i = vars[i].parent;
    return vars[i].kind;
}

fn sameQuot(a: Item, b: Item) bool {
    const x = a.quot orelse return false;
    const y = b.quot orelse return false;
    return x.code == y.code and x.curried.ptr == y.curried.ptr;
}

fn kindLetter(ch: u8) ?Kind {
    return switch (ch) {
        'n' => .num,
        'b' => .bool,
        's' => .str,
        'k' => .kw,
        'v' => .vec,
        'x' => .box,
        'm' => .map,
        'e' => .set,
        'r' => .array,
        'u' => .buffer,
        'o' => .ok,
        else => null,
    };
}

const Op = enum { one, make, field, assoc, dup, drop, swap, over, pick, compare, logic, same_type, call, curry, open, close, close_map, close_set, close_array, close_buffer, skip, get, remove, concat, fail, catch_, spawn, thread, add, pop_last, variant, store, drop_at, within, edge, lazy };

const ops: std.StaticStringMap(Op) = .initComptime(.{
    .{ "dup", .dup },          .{ "drop", .drop },           .{ "swap", .swap },
    .{ "over", .over },        .{ "pick", .pick },           .{ "<", .compare },
    .{ "and", .logic },        .{ "or", .logic },            .{ "not", .same_type },
    .{ "call", .call },
    .{ "time", .call },         .{ "profile", .call },        .{ "debug", .call },
    .{ "thread", .thread },
    .{ "curry", .curry },
    .{ "mark", .open },        .{ "mark>vec", .close },      .{ "mark>map", .close_map },
    .{ "mark>set", .close_set },
    .{ "mark>array", .close_array }, .{ "mark>buffer", .close_buffer }, .{ "skip", .skip },
    .{ "get", .get },          .{ "add", .add },             .{ "remove", .remove },
    .{ "concat", .concat },
    .{ "mark>struct", .make }, .{ "mark>one", .one }, .{ "field", .field },
    .{ "fail", .fail },          .{ "catch", .catch_ },          .{ "assoc", .assoc },
    .{ "spawn", .spawn },        .{ "pop", .pop_last },  .{ "variant", .variant },
    .{ "mark>list", .close },  .{ "mark>sorted-map", .close_map }, .{ "mark>sorted-set", .close_set },
    .{ "lazy-seq", .lazy },
    .{ "from", .within },      .{ "after", .within },        .{ "until", .within },
    .{ "lowest", .edge },      .{ "highest", .edge },
    .{ "set", .store },        .{ "rem", .drop_at },
});

pub const sigs: std.StaticStringMap([]const u8) = .initComptime(.{
    .{ "depth", "-- n" },          .{ "+", "n n -- n" },       .{ "-", "n n -- n" },
    .{ "*", "n n -- n" },          .{ "/", "n n -- n" },       .{ "mod", "n n -- n" },
    .{ "gcd", "n n -- n" },        .{ "lcm", "n n -- n" },     .{ "ratio", "n n -- n" },
    .{ "exact", "n -- n" },        .{ "floor", "n -- n" },     .{ "numerator", "n -- n" },
    .{ "denominator", "n -- n" },  .{ "sort", "v -- v" },      .{ "sort-by", "v v -- v" },
    .{ "ident?", "s -- b" },       .{ "=", ". . -- b" },       .{ "nil", "-- ." },
    .{ "true", "-- b" },           .{ "false", "-- b" },       .{ "length", ". -- n" },
    .{ "top-index", ". -- n" },
    .{ "substr", "s n n -- s" }, .{ ">str", ". -- s" },
    .{ "str>int", "s -- n" },      .{ ".", ". --" },           .{ "print", ". --" },
    .{ "cr", "--" },               .{ "emit", "n --" },        .{ ".s", "--" },
    .{ "random", "-- n" },         .{ "seed", "n --" },        .{ "<box>", ". -- x" },
    .{ "@", "x -- ." },            .{ "!", ". x --" },   .{ ">kw", "s -- k" },
    .{ "kw>str", "k -- s" },       .{ "str-loose", "s -- s" },
    .{ "type-of", ". -- k" },       .{ ">set", "v -- e" },
    .{ "new-buffer", "n k -- u" }, .{ "to-array", "v k -- r" }, .{ ">vec", ". -- v" },
    .{ "thaw", "r -- u" },         .{ "freeze", "u -- r" },     .{ "set!", "u n n --" },
    .{ "fill!", "u n --" },        .{ "array+", "r r -- r" },   .{ "array*", "r n -- r" },
    .{ "members", "e -- v" },      .{ "intersect", "e e -- e" },  .{ "difference", "e e -- e" },
    .{ "subset?", "e e -- b" },    .{ "has?", ". . -- b" },       .{ "is-type?", ". k -- b" },       .{ ">map", "v -- m" },
    .{ "at-or", "m . . -- ." },  .{ "keys", "m -- v" },
 .{ "words", "--" },         .{ "vocabs", "--" },
    .{ "auto-zig", "b --" },     .{ "zig-words", "--" },        .{ "zig-wait", "--" },
    .{ "gc", "--" },               .{ "mem", "-- n" },         .{ "read-file", "s -- ." },
    .{ "write-file", "s s -- o" },   .{ "append-file", "s s -- o" },   .{ "sleep", "n --" },       .{ "clock-start", "--" },
    .{ "sleep-until", "n --" },    .{ "yield", "--" },
    .{ "run-tasks", "--" },      .{ "ok", "-- o" },
    .{ "split", "s s -- v" },      .{ "join", "v s -- s" },     .{ "trim", "s -- s" },
    .{ "upper", "s -- s" },       .{ "lower", "s -- s" },      .{ "replace", "s s s -- s" },
    .{ "pad-left", "s n -- s" },  .{ "pad-right", "s n -- s" },
    .{ "read-line", "-- ." },      .{ "args", "-- v" },         .{ "exit", "n --" },
    .{ "assert", "b --" },         .{ "assert=", ". . --" },     .{ "bye", "--" },
    .{ "define", ". . --" },       .{ "parse-name", "-- ." },    .{ "peek-name", "-- ." },
    .{ "compile-literal", ". --" }, .{ "compile-word", ". --" }, .{ "date-time", "-- m" },
    .{ "delete-file", "s -- ." },  .{ "make-dir", "s -- ." },    .{ "list-dir", "s -- ." },
    .{ "env", "s -- ." },          .{ "exists?", "s -- b" },     .{ "fixed", "n n -- s" },
    .{ "index", ". . -- ." },      .{ ">list", ". -- v" },
    .{ "empty?", ". -- b" },       .{ "lazy-map", "v q -- v" },   .{ "lazy-filter", "v q -- v" },
    .{ "lazy-take-while", "v q -- v" }, .{ "lazy-take", "v n -- v" }, .{ "lazy-zip", "v v -- v" },
    .{ "lazy-iterate", ". q -- v" },
    .{ ">sorted-map", "m -- m" },  .{ ">sorted-set", ". -- e" },
    .{ "index-of", ". . -- n" },   .{ "load", "s --" },          .{ "require", "s --" },
    .{ "poll", "-- . b" },         .{ "self", "-- n" },          .{ "parent", "-- n" },
    .{ "send", "n . --" },         .{ "receive", "-- ." },       .{ "wait", "n --" },
    .{ "run-program", "v -- ." },  .{ "str>num", "s -- ." },
});

/// those of `math` that are not `n -- n`
pub const math_sigs: std.StaticStringMap([]const u8) = .initComptime(.{
    .{ "pow", "n n -- n" },      .{ "atan2", "n n -- n" }, .{ "hypot", "n n -- n" },
    .{ "log-base", "n n -- n" }, .{ "pi", "-- n" },        .{ "tau", "-- n" },
    .{ "e", "-- n" },
});

/// Is there an `any` in the signature, which lets the body go unchecked?
pub fn hasAny(s: *const sg.Sig) bool {
    for ([_][]const T{ s.in, s.out }) |side| for (side) |t| if (holdsAny(t)) return true;
    return false;
}

fn holdsAny(t: T) bool {
    return switch (t) {
        .any => true,
        .vec, .set, .box => |e| holdsAny(e.*),
        .map => |kv| holdsAny(kv[0].*) or holdsAny(kv[1].*),
        .quot => |s| hasAny(s),
        .variable, .kind, .record => false,
    };
}

const below_bracket = "a word between brackets takes a value from before them";

/// Why `code`, which is in no definition, cannot work: a word between brackets takes what
/// stands before them. Null if it does not, or if that cannot be seen. `room` is how many
/// values there are since the bracket `code` stands in, if it stands in one.
pub fn takesBelow(vm: *Vm, arena: std.mem.Allocator, code: *const Code, room: ?usize) error{OutOfMemory}!?[]const u8 {
    var c: Checker = .{ .vm = vm, .a = arena, .part = true };
    c.partOf(code, room) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Clash => return if (c.why.ptr == below_bracket.ptr) c.why else null,
        error.Unknown, error.Diverge => {},
    };
    return null;
}

pub const Arity = struct { in: usize, out: usize };

/// How many values `w` takes and leaves, where that is written down: by its signature, or
/// for a built-in in the tables here. A bracket's own words count as taking none.
pub fn arity(vm: *Vm, w: *const Word) ?Arity {
    if (w.sig) |s| return .{ .in = s.in.len, .out = s.out.len };
    if (w.impl != .prim) return null;
    if (vm.kernel.words.get(w.name) != w) {
        const m = vm.vocabs.get("math") orelse return null;
        if (m.words.get(w.name) != w) return null;
        return counted(math_sigs.get(w.name) orelse "n -- n");
    }
    if (sigs.get(w.name)) |s| return counted(s);
    return switch (ops.get(w.name) orelse return null) {
        .dup => .{ .in = 1, .out = 2 },
        .drop => .{ .in = 1, .out = 0 },
        .swap => .{ .in = 2, .out = 2 },
        .over => .{ .in = 2, .out = 3 },
        .compare, .logic => .{ .in = 2, .out = 1 },
        .same_type => .{ .in = 1, .out = 1 },
        .open, .one, .make, .close, .close_map, .close_set, .close_array, .close_buffer => .{ .in = 0, .out = 0 },
        else => null,
    };
}

fn counted(sig: []const u8) Arity {
    var n: Arity = .{ .in = 0, .out = 0 };
    var out = false;
    var parts = std.mem.tokenizeScalar(u8, sig, ' ');
    while (parts.next()) |p| {
        if (std.mem.eql(u8, p, "--")) {
            out = true;
        } else if (out) n.out += 1 else n.in += 1;
    }
    return n;
}

/// Does counting alone show that no word in `code` takes from before a bracket? False
/// where it cannot tell: a branch, a loop, a word whose arity is not written down, or one
/// that does reach too far. `takesBelow` looks properly then.
pub fn countsRight(vm: *Vm, code: *const Code, room: ?usize) bool {
    var depth: usize = room orelse 0;
    var floors: [16]usize = undefined;
    var open: usize = 0;
    var inside = room != null;
    var floor: usize = 0;
    for (code.ops) |op| switch (op) {
        .push, .local_get => depth += 1,
        .local_set => {
            if (inside and depth <= floor) return false;
            depth -|= 1;
        },
        .call => |w| {
            const n = arity(vm, w) orelse return false;
            if (vm.kernel.words.get(w.name) == w) if (ops.get(w.name)) |o| switch (o) {
                .open => {
                    if (open == floors.len) return false;
                    floors[open] = if (inside) floor else std.math.maxInt(usize);
                    open += 1;
                    floor = depth;
                    inside = true;
                    continue;
                },
                .close, .close_map, .close_set, .close_array, .close_buffer, .make => {
                    // the bracket `code` stands in may close here
                    if (open == 0) return op.call == code.ops[code.ops.len - 1].call;
                    open -= 1;
                    depth = floor + 1;
                    inside = floors[open] != std.math.maxInt(usize);
                    floor = if (inside) floors[open] else 0;
                    continue;
                },
                else => {},
            };
            if (inside and depth - floor < n.in) return false;
            depth = (depth -| n.in) + n.out;
        },
        else => return false,
    };
    return true;
}

/// Infer what `word` does to the stack. What the result points to lives in `arena`.
pub fn infer(vm: *Vm, arena: std.mem.Allocator, word: *Word) error{OutOfMemory}!Result {
    var c: Checker = .{ .vm = vm, .a = arena };
    if (word.sig) |s| {
        c.checkDeclared(word, s) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Clash => return .{ .clash = c.why },
            // not all of it could be followed: only `any` lets that pass
            error.Unknown => return if (hasAny(s)) .{ .declared = s } else .{ .unknown = c.why },
            error.Diverge => {},
        };
        return .{ .declared = s };
    }
    c.callWord(word) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.Clash => .{ .clash = c.why },
        error.Unknown => .{ .unknown = c.why },
        error.Diverge => .diverges,
    };
    const n = c.state.used;
    const out = c.state.stack.items;
    const in_kinds = try arena.alloc(?Kind, n);
    const in_vars = try arena.alloc(u32, n);
    // inputs were found top first
    for (0..n) |i| {
        const v = c.inputs.items[n - 1 - i].ty;
        in_vars[i] = c.find(v);
        in_kinds[i] = c.kindOf(v);
    }
    const out_kinds = try arena.alloc(?Kind, out.len);
    const out_vars = try arena.alloc(u32, out.len);
    for (out, out_kinds, out_vars) |x, *k, *v| {
        v.* = c.find(x.ty);
        k.* = c.kindOf(x.ty);
    }
    return .{ .effect = .{ .in = in_kinds, .out = out_kinds, .in_vars = in_vars, .out_vars = out_vars } };
}
