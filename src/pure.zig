//! Pure words. `: sq dup * ; pure` checks, once, that nothing the word runs has an effect:
//! no output or input, files, time, tasks, chance, or boxes. A quotation written in the
//! word is checked with it. One the word is handed is not: a pure word is as pure as the
//! quotations it is given.
const std = @import("std");
const vm_mod = @import("vm.zig");
const Vm = vm_mod.Vm;
const Value = vm_mod.Value;
const Word = vm_mod.Word;
const Code = vm_mod.Code;

/// The kernel's primitives without effects; `math` is without them altogether. Any other
/// primitive is taken to have one.
const clean: std.StaticStringMap(void) = .initComptime(blk: {
    const names = [_][]const u8{
        "dup",    "drop",         "swap",      "over",          "pick",        "depth",   "+",         "-",             "*",           "/",       "mod",
        "gcd",    "lcm",          "sort",      "sort-by",       "ident?",      "ratio",   "exact",
        "floor",  "numerator",    "denominator", "=",           "<",           "and",     "or",
        "not",    "nil",          "true",      "false",         "call",        
        "curry",
        "length", "concat", "get", "has?", "add", "remove",       "substr",    ">str",          "str>int",     "mark",    "mark>vec",
        "mark>map", "mark>set", ">set", "members", "intersect",
        "difference", "mark>array", "mark>buffer", "new-buffer", "buffer",
        "to-array", ">array", ">vec", "thaw", "freeze", "array+", "array*", "subset?", "mark>struct", "mark>one", "field",    "variant",              "pop", "assoc",      ">kw",       "kw>str",        "str-loose",   
        "type-of", "is",        "is-type?",      ">map",      "at-or",            "keys",    
        "fail",   "catch",        "ok",            "split",       "join",    "trim",
        "str>num", "upper",       "lower",         "replace",     "index-of", "fixed",
        "pad-left", "pad-right",  "assert",        "assert=",     "skip",
        // not `set`: it changes a buffer
        "rem",      "index", "top-index", "lazy-seq", "empty?",
        "lazy-map", "lazy-filter", "lazy-take-while", "lazy-take", "lazy-zip", "lazy-iterate",
        "mark>list", "mark>sorted-map", "mark>sorted-set", ">list", ">sorted-map", ">sorted-set",
        "from", "after", "until", "lowest", "highest",
    };
    var out: [names.len]struct { []const u8 } = undefined;
    for (&out, names) |*o, n| o.* = .{n};
    break :blk out;
});

/// Library words that keep a box of their own to build a result, which no caller sees.
const trusted = [_][]const u8{ "each", "map", "filter", "fold", "iota" };

const Check = struct {
    vm: *Vm,
    seen: std.ArrayList(*const Code) = .empty,
    /// what has the effect
    culprit: []const u8 = "",

    fn word(c: *Check, w: *const Word) error{OutOfMemory}!bool {
        // a word marked pure is looked at again: what it calls may have been redefined since
        for (trusted) |t| if (c.vm.kernel.words.get(t) == w) return true;
        c.culprit = w.name;
        switch (w.impl) {
            .code => |body| return c.code(body),
            .closure => |cl| {
                for (cl.curried) |v| if (!try c.value(v)) return false;
                return c.code(cl.code);
            },
            .prim => {
                if (c.vm.kernel.words.get(w.name) == w) return clean.has(w.name);
                const m = c.vm.vocabs.get("math") orelse return false;
                return m.words.get(w.name) == w;
            },
            .undefined, .immediate => return false,
        }
    }

    fn code(c: *Check, body: *const Code) error{OutOfMemory}!bool {
        for (c.seen.items) |x| if (x == body) return true;
        try c.seen.append(c.vm.a, body);
        for (body.ops) |op| switch (op) {
            .push => |v| if (!try c.value(v)) return false,
            .call => |w| if (!try c.word(w)) return false,
            else => {},
        };
        return true;
    }

    fn value(c: *Check, v: Value) error{OutOfMemory}!bool {
        if (!vm_mod.descend()) return false;
        defer vm_mod.ascend();
        switch (v) {
            .quot => |q| {
                for (q.curried) |x| if (!try c.value(x)) return false;
                return c.code(q.code);
            },
            // what a box holds can change between two calls
            .box => {
                c.culprit = "a box";
                return false;
            },
            .word => |w| return c.word(w),
            else => return true,
        }
    }
};

/// What keeps `w` from being pure, or null when nothing does.
pub fn impurity(vm: *Vm, w: *const Word) error{OutOfMemory}!?[]const u8 {
    var c: Check = .{ .vm = vm };
    return if (try c.word(w)) null else c.culprit;
}
