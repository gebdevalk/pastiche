//! Values, the compiler (tokens -> Code) and the inner interpreter.
//!
//! Memory: everything the language allocates (strings, closures, code) comes from one
//! allocator handed to `Vm.init`, normally a `Heap` (heap.zig): what is freed is used
//! again at once, and `gc` collects the rest when the user asks.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const lexer = @import("lexer.zig");
const data_lists = @import("data.zig");
const Lexer = lexer.Lexer;
const Token = lexer.Token;
pub const rational = @import("rational.zig");
pub const coverage = @import("coverage.zig");
pub const Heap = @import("heap.zig").Heap;
const help = @import("help.zig");
const prims = @import("prims.zig");
const tasks_mod = @import("tasks.zig");
const basics = @import("basics.zig");
const types = @import("types.zig");
const signature = @import("signature.zig");
const gear = @import("gear.zig");
const auto = @import("auto.zig");
const jit = @import("jit.zig");
const fibers = @import("fibers.zig");
pub const records = @import("record.zig");
const arrays = @import("arrays.zig");

pub const Error = error{
    StackUnderflow,
    StackOverflow,
    TypeMismatch,
    OutOfRange,
    UnknownWord,
    UnknownVocab,
    UndefinedWord,
    DivideByZero,
    CallDepth,
    Syntax,
    UnterminatedString,
    FileFailed,
    Quit,
    Failed,
    TooDeep,
} || Allocator.Error || Io.Writer.Error;

/// Fixed capacity of the call-frame stack; deeper is `error.CallDepth`.
const max_depth = 50_000;

/// Fixed capacities, allocated once in `Vm.init`; none of these ever grows
/// (overflow is `error.StackOverflow`).
/// The data stack: one plain array of any values. It is not on the heap, so it is never
/// collected; the collector only looks at the cells in use.
pub const Cells = [16384]Value;
const marks_size = 1024; // open `{` marks
/// the heap may grow to this before the first collection, and never collects below it
/// how long the collector goes on at a time, and what it is given for the rest of its work
/// when it has a gap to do it in
const gc_turn = 200 * std.time.ns_per_us;
const gc_gap = std.time.ns_per_ms;
const locals_size = 131072; // locals frames, values (all live frames together)
/// files loading files; deeper is a file that loads itself
const max_loading = 64;

/// How deep values may be nested in one another where they are walked (compared, hashed,
/// copied). The walks recurse on the machine stack, which must not run out.
const max_nesting = 10_000;
threadlocal var nesting: u32 = 0;
/// set by a walk that went too deep; the word that ran it then fails
pub threadlocal var too_deep = false;

/// One level down in a walk. False, and `too_deep` set, when that is one too many;
/// otherwise `ascend` afterwards.
pub fn descend() bool {
    if (nesting >= max_nesting) {
        too_deep = true;
        return false;
    }
    nesting += 1;
    return true;
}
pub fn ascend() void {
    nesting -= 1;
}

/// What tasks and threads have failed with: they go on without the one that failed, so
/// this is how the program's end knows.
pub var background_failures: std.atomic.Value(usize) = .init(0);

// ---------------------------------------------------------------- values --

pub const Value = union(enum) {
    int: i64,
    /// An exact fraction in lowest terms; a whole one stays a fraction (see rational.zig).
    rat: rational.Rat,
    /// A decimal: `0.5`. Arithmetic with one gives one.
    float: f64,
    boolean: bool,
    str: []const u8,
    quot: *Closure,
    /// vectors and maps never change: an update makes a new one (pvec.zig, pmap.zig)
    vec: *const Vec,
    box: *Value,
    map: *const Map,
    array: *const arrays.Array,
    buffer: *arrays.Array,
    /// the members are the keys
    set: *const Map,
    record: *const records.Record,
    /// An interned keyword (`:seq`): the same name is always the same pointer,
    /// so equality and hashing are on the address.
    kw: []const u8,
    /// An error, as in Zig: a name and nothing more (`error.file-not-found`). Words
    /// return it like any value; names are interned as keywords are.
    @"error": []const u8,
    /// what a word that can fail and has nothing to give leaves when it did not
    ok,
    word: *Word,
    nil,
    /// these never change either (plist.zig, ptree.zig)
    list: *const List,
    sorted_map: *const Tree,
    /// the members are the keys
    sorted_set: *const Tree,
    /// an item is worked out when it is asked for (lazy.zig)
    lazy: *lazies.Lazy,
};

const lazies = @import("lazy.zig");
pub const List = @import("plist.zig").PList(Value);
/// keys in the order of `<`
pub const Tree = @import("ptree.zig").PTree(Value, Value, struct {
    pub const Error = @import("vm.zig").Error;
    pub const order = @import("prims.zig").order;
});

pub const Vec = @import("pvec.zig").PVec(Value);

fn hashInt(i: i64) u32 {
    return @truncate(std.hash.Wyhash.hash(1, std.mem.asBytes(&i)));
}

/// Map keys are numbers, bools, strings, keywords and vectors of these, which never
/// change. Equal numbers hash alike: a whole
/// one as its int, any other as its decimal. A keyword hashes by its name, so the order
/// of a map's entries is the same from one run to the next.
pub const KeyContext = struct {
    /// a bit for the type of the key, and one for that of the value
    pub fn mark(k: Value, v: Value) u16 {
        return markOf(k) | markOf(v) << 8;
    }
    pub fn markOf(v: Value) u16 {
        return switch (v) {
            .int => 1,
            .float => 2,
            .boolean => 4,
            .str => 8,
            .rat => 16,
            else => 32,
        };
    }
    pub fn hash(k: Value) u32 {
        return switch (k) {
            .int => |i| hashInt(i),
            .rat => |r| if (r.den == 1) hashInt(r.num) else hashFloat(number(k).?),
            .float => |f| if (@floor(f) == f and f >= -0x1p63 and f < 0x1p63) hashInt(@intFromFloat(f)) else hashFloat(f),
            .boolean => |b| if (b) 0x9e3779b1 else 0x85ebca6b,
            .str => |s| @truncate(std.hash.Wyhash.hash(2, s)),
            .kw => |s| @truncate(std.hash.Wyhash.hash(3, s)),
            // from its items, in order, so that equal vectors hash alike
            .vec => |v| blk: {
                var h: u32 = hashInt(@intCast(v.len));
                for (0..v.len) |i| h = std.math.rotl(u32, h, 5) *% 0x9e3779b1 ^ hash(v.get(i));
                break :blk h;
            },
            else => 0,
        };
    }
    pub fn eql(a: Value, b: Value) bool {
        return valuesEqual(a, b);
    }
};
pub const Map = @import("pmap.zig").PMap(Value, Value, KeyContext);

pub fn isKey(v: Value) bool {
    return switch (v) {
        .int, .rat, .float, .boolean, .str, .kw => true,
        // not one that holds something that could change, or that has no hash
        .vec => |x| blk: {
            if (!descend()) break :blk false;
            defer ascend();
            break :blk for (0..x.len) |i| {
                if (!isKey(x.get(i))) break false;
            } else true;
        },
        else => false,
    };
}

fn hashFloat(f: f64) u32 {
    return @truncate(std.hash.Wyhash.hash(4, std.mem.asBytes(&f)));
}

/// any number as a float; null for what is none
pub fn number(v: Value) ?f64 {
    return switch (v) {
        .int => |i| @floatFromInt(i),
        .rat => |r| @as(f64, @floatFromInt(r.num)) / @as(f64, @floatFromInt(r.den)),
        .float => |f| f,
        else => null,
    };
}

/// the whole number a value is exactly, if it is an int or a whole fraction
pub fn wholeOf(v: Value) ?i64 {
    return switch (v) {
        .int => |i| i,
        .rat => |r| if (r.den == 1) r.num else null,
        else => null,
    };
}

/// An int against a decimal, exactly: turning the int into a decimal would round a large
/// one. Null for a decimal that is not a number.
pub fn orderIntFloat(i: i64, f: f64) ?std.math.Order {
    if (std.math.isNan(f)) return null;
    if (f >= 0x1p63) return .lt;
    if (f < -0x1p63) return .gt;
    const below = @floor(f);
    const whole: i64 = @intFromFloat(below);
    if (i != whole) return std.math.order(i, whole);
    return if (f > below) .lt else .eq;
}

fn sameItems(x: anytype, y: anytype) bool {
    if (x.len != y.len) return false;
    for (0..x.len) |i| if (!valuesEqual(x.get(i), y.get(i))) return false;
    return true;
}
fn sameSorted(x: *const Tree, y: *const Tree) bool {
    if (x.count() != y.count()) return false;
    for (0..x.count()) |i| {
        const p = x.nth(i);
        const q = y.nth(i);
        if (!valuesEqual(p.key, q.key) or !valuesEqual(p.value, q.value)) return false;
    }
    return true;
}
fn sameAsHashed(x: *const Tree, y: *const Map) bool {
    if (x.count() != y.count) return false;
    for (0..x.count()) |i| {
        const e = x.nth(i);
        if (!valuesEqual(e.value, y.get(e.key) orelse return false)) return false;
    }
    return true;
}

pub fn valuesEqual(a: Value, b: Value) bool {
    if (!descend()) return false;
    defer ascend();
    if (a == .float or b == .float) {
        if (b == .float) {
            if (wholeOf(a)) |i| return orderIntFloat(i, b.float) == .eq;
        }
        if (a == .float) {
            if (wholeOf(b)) |i| return orderIntFloat(i, a.float) == .eq;
        }
        const x = number(a) orelse return false;
        const y = number(b) orelse return false;
        return x == y;
    }
    return switch (a) {
        .int => |x| switch (b) {
            .int => |y| x == y,
            .rat => |r| r.den == 1 and r.num == x,
            else => false,
        },
        .rat => |x| switch (b) {
            .rat => |r| r.num == x.num and r.den == x.den,
            .int => |y| x.den == 1 and x.num == y,
            else => false,
        },
        .float => unreachable, // compared above
        .boolean => |x| b == .boolean and b.boolean == x,
        .str => |x| b == .str and std.mem.eql(u8, x, b.str),
        .kw => |x| b == .kw and b.kw.ptr == x.ptr,
        .@"error" => |x| b == .@"error" and b.@"error".ptr == x.ptr,
        .word => |x| b == .word and b.word == x,
        .quot => |x| b == .quot and b.quot == x,
        .box => |x| b == .box and b.box == x,
        .map => |x| blk: {
            if (b == .sorted_map) break :blk sameAsHashed(b.sorted_map, x);
            if (b != .map) break :blk false;
            if (x == b.map) break :blk true;
            if (x.count != b.map.count) break :blk false;
            break :blk x.within(b.map.*, valuesEqual);
        },
        .vec => |x| blk: {
            if (b == .list) break :blk sameItems(x, b.list);
            if (b == .lazy) break :blk lazies.equal(b.lazy, a);
            if (b != .vec) break :blk false;
            if (x == b.vec) break :blk true;
            if (x.len != b.vec.len) break :blk false;
            for (0..x.len) |i| if (!valuesEqual(x.get(i), b.vec.get(i))) break :blk false;
            break :blk true;
        },
        .record => |x| blk: {
            if (b != .record or b.record.type != x.type or b.record.tag != x.tag) break :blk false;
            for (x.values, b.record.values) |p, q| if (!valuesEqual(p, q)) break :blk false;
            break :blk true;
        },
        .set => |x| if (b == .sorted_set)
            sameAsHashed(b.sorted_set, x)
        else
            b == .set and x.count == b.set.count and x.within(b.set.*, valuesEqual),
        // a list is equal to a vector of the same items, and a sorted map or set to one that
        // is not, as in Clojure
        .list => |x| switch (b) {
            .list => |y| x == y or sameItems(x, y),
            .vec => |y| sameItems(x, y),
            .lazy => |y| lazies.equal(y, a),
            else => false,
        },
        .lazy => |x| lazies.equal(x, b),
        .sorted_map => |x| switch (b) {
            .sorted_map => |y| x == y or sameSorted(x, y),
            .map => |y| sameAsHashed(x, y),
            else => false,
        },
        .sorted_set => |x| switch (b) {
            .sorted_set => |y| x == y or sameSorted(x, y),
            .set => |y| sameAsHashed(x, y),
            else => false,
        },
        .array => |x| b == .array and x.same(b.array.*),
        .buffer => |x| b == .buffer and b.buffer == x,
        .nil => b == .nil,
        .ok => b == .ok,
    };
}

/// A quotation at runtime: compiled code + values pushed before the body runs
/// (`curried`). What it reads from the bodies around it is curried in.
pub const Closure = struct {
    code: *const Code,
    curried: []const Value,
};

pub const Code = struct {
    ops: []const Op,
    nslots: u32,
    /// the definition it was written in, for error traces; empty at the top level
    name: []const u8 = "",
    /// a `'( )` and not the definition's own body
    quote: bool = false,
    /// the file it was read from, "" for the prompt, and the line of each op
    file: []const u8 = "",
    lines: []const u32 = &.{},
};

/// The word that failed, and the body its frame was running if that was dropped first.
pub const Failure = struct { word: []const u8, body: ?*const Code };

pub const Op = union(enum) {
    push: Value,
    /// `try`: leave the definition if an error is on top
    @"try",
    call: *Word,
    local_get: u32,
    local_set: u32,
    /// `match`: take a union and go on at the arm for its variant
    match: *Match,
    /// go on so many ops further: from the end of an arm to the end of its `match`
    jump: u32,
    /// `if` and each test of `cond`: take a flag and, if it is false, go `to` ops further.
    /// What runs when it is true ends there; what runs when it is false ends at `end`.
    branch: struct { to: u32, end: u32 },
    /// where a `while` starts: how far on its branch and its end are. It does nothing
    loop_top: struct { branch: u32, end: u32 },
    /// go back to the test of a `while`
    back: u32,
    /// `for`: take the step if `stepped`, the limit and the start into three slots
    for_start: struct { slot: u32, stepped: bool },
    /// push the index, or leave the loop
    for_next: struct { slot: u32, exit: u32 },
    /// step the index and go back to `for_next`
    for_back: struct { slot: u32, back: u32 },
};

/// The arms of a `match`. Offsets count from the op after it, so that ops put in front of
/// a body leave them right.
pub const Match = struct {
    arms: []const Arm,
    /// where `else` starts, if it has one
    other: ?u32,
    /// where `end` is
    end: u32 = 0,

    pub const Arm = struct {
        /// the variant, interned
        name: []const u8,
        at: u32,
        /// the arm names what the variant carries, so it must carry something
        bound: bool,
    };
};

/// One activation on the call-frame stack. `code` frames run ops; the other
/// kinds are the loop words `times` and `while`, kept as state so that they
/// need no native recursion either.
pub const Frame = struct {
    /// `native`: machine code that stopped part of the way (fibers.zig)
    kind: enum(u8) { code, pause, timed, native } = .code,
    /// Set when entering reserved `ls` slots, so popping releases them.
    locals: bool = false,
    /// code: the next op; counted: a pass has run.
    ip: u32 = 0,
    base: u32 = 0,
    saved_fp: u32 = 0,
    /// code, native: the body being run; loops: the condition / body closure.
    a: extern union { code: *const Code, q: *Closure } = undefined,
    /// times: remaining count; while: the body closure; counted: the index.
    b: extern union { n: i64, body: *Closure } = undefined,
};

/// A named set of words. The search order is `current`, then the vocabularies
/// put there with `use:` (front first), then `kernel`, which is always last.
pub const Vocab = struct {
    name: []const u8,
    words: std.StringHashMapUnmanaged(*Word) = .empty,
    /// made by loading a module's files
    loaded: bool = false,
    /// `close:`: its words stay as they are, and it takes no more
    closed: bool = false,
};

/// What `saveVocabs` captures, so a file's `use:` and `in:` can be undone.
pub const VocabState = struct { current: *Vocab, order: []*Vocab };

/// Files by the name they were asked for. Its memory is its own, not the VM's heap.
pub const Found = struct {
    a: Allocator,
    files: std.StringArrayHashMapUnmanaged([]const u8) = .empty,
};

pub const Prim = *const fn (vm: *Vm) Error!void;

pub const Word = struct {
    name: []const u8,
    /// Set by `immediate`: a word defined in the language that runs while compiling.
    imm: bool = false,
    /// made from a Zig function (native.zig)
    zig: bool = false,
    /// where it was defined, "" for the prompt and the library's own
    file: []const u8 = "",
    line: u32 = 0,
    /// Visible to its own vocabulary only: `use:` does not export it.
    private: bool = false,
    /// The text that defined it, for `see`, `edit` and `save`.
    source: []const u8 = "",
    /// When it was first defined outside the prelude; 0 for the prelude's and built-ins.
    seq: u32 = 0,
    /// Checked by `pure` to have no effect.
    pure: bool = false,
    /// What `help` shows: the definition's comments and first line, or a
    /// primitive's description (help.zig).
    doc: []const u8 = "",
    /// How often it ran, when built for coverage.
    hits: coverage.Hits = undefined,
    /// the signature it was defined with, which binds it and its callers
    sig: ?*const signature.Sig = null,
    /// its machine code, made when it is first called (jit.zig)
    jit: jit.State = .untried,
    /// its translation to Zig, good for as long as `impl` is what was translated (gear.zig)
    gear: ?*const gear.Gear = null,
    /// what does this for a lazy sequence
    lazy: ?*const lazies.Instead = null,
    /// how busy it is, while busy words are looked for (auto.zig)
    heat: auto.Heat = .{},
    impl: union(enum) {
        undefined,
        prim: Prim,
        /// Runs at compile time (syntax), never compiled as a call.
        immediate: Prim,
        code: *const Code,
        closure: *Closure,
    } = .undefined,
};

// -------------------------------------------------------------- compiler --

/// Compile-time local names: one per word body and per quotation. Slots are
/// indices into the runtime frame. Scopes do not nest: a body cannot see the
/// locals of the body it is written in.
const Scope = struct {
    names: std.ArrayList([]const u8) = .empty,

    fn find(self: *const Scope, name: []const u8) ?u32 {
        var i = self.names.items.len;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, self.names.items[i], name)) return @intCast(i);
        }
        return null;
    }

    fn declare(self: *Scope, a: Allocator, name: []const u8) !u32 {
        if (self.find(name)) |i| return i;
        try self.names.append(a, name);
        return @intCast(self.names.items.len - 1);
    }
};

const Capture = struct { from: u32, to: u32 };

/// A `match`, `if`, `cond`, `while`, `for` or `loop` that has not reached its `end`.
const Block = struct {
    kind: enum { match, @"if", cond, @"while", @"for", loop },
    /// where its first op is in the body
    at: usize,
    braces: usize,
    /// what comes next: the first `|`, a test before `?`, what runs, what runs after the
    /// last divider; in a `loop`, the `|` after its test and then its step
    part: enum { start, @"test", body, other, tested, step } = .body,
    /// of a `loop`: where its step starts, the step set aside until the body is in, and
    /// the slots of the names it steps
    step_at: usize = 0,
    step_ops: []const Op = &.{},
    step_lines: []const u32 = &.{},
    names: std.ArrayList(u32) = .empty,
    /// where the test being read starts
    test_at: usize = 0,
    /// branches to be told where their other side and their end are
    branches: std.ArrayList(usize) = .empty,
    /// the jumps over what follows, to be told where the end is
    jumps: std.ArrayList(usize) = .empty,
    // of a `match`
    table: ?*Match = null,
    arms: std.ArrayList(Match.Arm) = .empty,
    other: ?u32 = null,
    /// of a `for`
    slot: u32 = 0,
    index: []const u8 = "",
    /// of `if'` and its kin, whose parts are quotations and which need no `end`
    given: ?Given = null,
};

/// How far `if'`, `when'` or `while'` has got with the quotations after it.
const Given = struct {
    word: enum { @"if", when, @"while" },
    /// where the quotation being read starts
    from: usize,
    /// how many have been read
    count: usize = 0,

    fn form(g: Given) []const u8 {
        return switch (g.word) {
            .@"if" => "if': it is written `flag if' '(yes) '(no)`",
            .when => "when': it is written `flag when' '(body)`",
            .@"while" => "while': it is written `x while' '(test) '(step)`",
        };
    }
};

const Builder = struct {
    /// `block` is a `match` outside any body: it runs at its `end`
    kind: enum { def, quote, block },
    blocks: std.ArrayList(Block) = .empty,
    ops: std.ArrayList(Op) = .empty,
    lines: std.ArrayList(u32) = .empty,
    scope: *Scope,
    /// the locals of bodies around a quotation that it reads: where each is out there,
    /// and where in here
    captures: std.ArrayList(Capture) = .empty,
    /// how many brackets were open when the body began
    braces: usize,
};

// -------------------------------------------------------------------- vm --

pub const Brace = union(enum) { vec, list, array: records.FieldKind, buffer: records.FieldKind, map, set, sorted_map, sorted_set, record: *OpenRecord };

/// A struct literal not yet closed.
pub const OpenRecord = struct {
    type: *const records.Type,
    /// the fields named so far, in the order written; empty for a literal by position
    named: std.ArrayList(u32) = .empty,
    /// how long the body was when the literal opened
    at: usize = 0,
};

pub const TypeSource = struct { name: []const u8, text: []const u8 };

pub const Vm = struct {
    a: Allocator,
    out: *Io.Writer,
    /// set by the program that gave `a` out of a `Heap`: `gc` and `mem` work then
    heap: ?*Heap = null,
    /// set by the program that has one: files can be read when it is
    io: ?Io = null,

    vocabs: std.StringHashMapUnmanaged(*Vocab) = .empty,
    /// Always the last vocabulary searched; every primitive and the prelude live here.
    kernel: *Vocab = undefined,
    /// Where `:` and `define` put new words (`in:` changes it).
    current: *Vocab = undefined,
    /// where the program's own words go: `user` once the library is loaded, so that a
    /// definition hides a word of the library and leaves the library as it was
    home: *Vocab = undefined,
    /// `refer` aliases: `alias/name` is `name` of the vocabulary.
    aliases: std.StringHashMapUnmanaged(*Vocab) = .empty,
    /// `use:` vocabularies, front first.
    order: std.ArrayList(*Vocab) = .empty,
    cells: *Cells = undefined,
    /// The part of `cells` in use by what is running. A task's begins above what the
    /// caller of `run-tasks` has there.
    stack: std.ArrayList(Value) = .empty,
    /// Stack depths recorded by `mark`, consumed by `mark>vec` and its kin.
    marks: std.ArrayList(usize) = .empty,
    /// Locals frames. The top-level frame (REPL `to` locals) sits at index 0.
    ls: std.ArrayList(Value) = .empty,
    fp: usize = 0,
    frames: std.ArrayList(Frame) = .empty,

    /// spawned and not yet at their end (tasks.zig)
    tasks: std.ArrayList(*tasks_mod.Task) = .empty,
    running: ?*tasks_mod.Task = null,
    /// compile what can be to machine code; `PASTICHE_JIT=0` leaves it all interpreted
    native: bool = true,
    /// even words so small that the interpreter is quicker, which is what the tests want;
    /// `PASTICHE_JIT=all` asks for it
    native_small: bool = @import("builtin").is_test,
    /// the slots native code works on
    jit_stack: []i64 = &.{},
    jit_quotes: jit.Quotes = .empty,
    jit_code: std.ArrayList([]align(std.heap.page_size_min) u8) = .empty,
    /// stacks for native code in tasks, and the one now in use
    fibers: std.ArrayList(*fibers.Fiber) = .empty,
    fiber: ?*fibers.Fiber = null,
    /// compiled code is running that must not be left half done, whatever stack it is on
    whole: bool = false,
    /// passes native code may make before it looks at the clock
    ticks: i64 = 0,
    /// the frame the innermost `execute` runs down to: a task stops only at 0
    floor: usize = 0,
    /// counts the times a task has stopped, to keep them in order
    turns: u64 = 0,
    /// what the program was started with, and how it is to end
    args: []const []const u8 = &.{},
    quit: bool = false,
    exit_code: u8 = 0,
    /// where `read-line` reads
    input: std.posix.fd_t = 0,
    /// the directory of the source being run, for `load`
    dir: []const u8 = "",
    /// how many `load`s are running, and where the innermost one failed
    loading: usize = 0,
    load_note: []const u8 = "",

    /// the declaration of each struct and union, for `see` and `save`
    type_sources: std.ArrayList(TypeSource) = .empty,
    /// the text of the definition being read, over as many inputs as it takes
    def_text: std.ArrayList(u8) = .empty,
    /// where in the current input that text goes on
    def_from: usize = 0,
    /// where the last definition or declaration of the current input ended
    said: usize = 0,
    defined: u32 = 0,
    /// what `edit` was last given, and whether it did not load
    edit_name: []const u8 = "",
    edit_text: []const u8 = "",
    edit_failed: bool = false,
    /// the editor's command, when not `$VISUAL` or `$EDITOR`
    editor: ?[]const u8 = null,

    failed: ?Failure = null,
    /// the files `require` has loaded
    required: std.StringHashMapUnmanaged(void) = .empty,
    /// folders searched for modules and `require`, after the asking file's own: a
    /// project's sources and dependencies
    search: []const []const u8 = &.{},
    /// the files a standalone program carries, by their name from a source folder
    bundle: ?*const std.StringHashMapUnmanaged([]const u8) = null,
    /// where each file found is noted, when a program is being built
    found: ?*Found = null,
    /// the file being read, "" at the prompt
    file: []const u8 = "",
    /// a place in that file and its line, so lines are counted from the last one asked
    line_at: struct { src: [*]const u8 = "", off: usize = 0, line: u32 = 1 } = .{},
    /// set while a program is profiled or debugged (debug.zig)
    watch: ?*@import("debug.zig").Watch = null,
    /// the terminal, when `out` collects what is printed to show it later
    console: ?*Io.Writer = null,
    capture: ?*Io.Writer.Allocating = null,
    /// the C functions declared (ffi.zig)
    foreign: std.ArrayList(*const @import("ffi.zig").Foreign) = .empty,
    /// the words made from Zig functions (native.zig)
    natives: std.ArrayList(*const @import("native.zig").Native) = .empty,
    /// where the last string made may be added to (strings.zig)
    tail: @import("strings.zig").Tail = .{},
    /// strings as native code holds them, still to be given out (jit.zig)
    heads: []jit.Head = &.{},
    /// the same for unions, and the struct and union types it has met
    carried: []jit.Carried = &.{},
    known: [jit.max_known]jit.Known = undefined,
    nknown: usize = 0,
    /// and what the items were of the vectors
    rows: [jit.max_rows]jit.Ty = undefined,
    nrows: usize = 0,
    /// those a block now running has written in it
    jit_kept: []const *const jit.Head = &.{},
    /// how deep translated code and what it calls are on the machine stack
    gear_depth: u32 = 0,
    /// busy words are looked for, to translate (auto.zig)
    auto: ?*auto.Auto = null,
    /// going round a loop has more to see to: a task running, or `auto`
    rounds: bool = false,
    /// read the source without running it: what a language server does (lsp.zig)
    dry: bool = false,
    /// the last string at the top of a source only read, for `require` and `load`
    dry_string: ?[]const u8 = null,
    /// a source that only describes something (project.pstc): no calls into C
    data_only: bool = false,
    /// the modules being loaded, outermost first
    modules: std.ArrayList([]const u8) = .empty,
    /// where the last error happened, for the report
    trace_note: []const u8 = "",

    /// how long the last collection in one go took
    gc_whole: i128 = 0,

    /// when the running task is to be interrupted
    slice_end: i128 = 0,

    // compiler state
    /// the `'[ ]` being read, if any
    data: data_lists.State = .{},
    lex: ?*Lexer = null,
    builders: std.ArrayList(Builder) = .empty,
    /// the brackets open in the source, so each is closed by its own
    braces: std.ArrayList(Brace) = .empty,
    /// the structs declared, by name
    structs: std.StringHashMapUnmanaged(*const records.Type) = .empty,
    top: *Scope,
    def_word: ?*Word = null,
    /// the signature of the definition being compiled, if its comment is one
    def_sig: ?*const signature.Sig = null,
    /// what its stack comment says it takes and leaves
    def_effect: ?Declared = null,
    /// what that word had before, put back if the definition is refused
    def_old: struct { doc: []const u8, imm: bool, new: bool, vocab: *Vocab } = undefined,
    /// The word most recently finished by `;`, for `immediate`.
    last_def: ?*Word = null,
    /// Between `<private` and `private>`: new words are private.
    private_mode: bool = false,
    keywords: std.StringHashMapUnmanaged(void) = .empty,
    /// Token that caused the last error, for messages.
    err_token: []const u8 = "",
    /// why a definition was refused, when its types were the reason
    type_note: []const u8 = "",
    /// the text `eval` was reading when it failed, and where the failing token began
    err_src: []const u8 = "",
    err_offset: usize = 0,
    /// what was accepted but looks like a mistake
    warnings: std.ArrayList(Warning) = .empty,

    pub const Warning = struct {
        /// empty at the prompt
        file: []const u8,
        /// where in its source, and as a line and a column counted from 1
        offset: usize,
        line: usize,
        column: usize,
        message: []const u8,
    };

    /// Note a doubtful piece of the source at `offset`, and say it on the error output. A
    /// built program says nothing to its user, and a language server shows it itself.
    pub fn warn(self: *Vm, offset: usize, message: []const u8) Error!void {
        const src = if (self.lex) |lx| lx.src else "";
        const off = @min(offset, src.len);
        const start = if (std.mem.lastIndexOfScalar(u8, src[0..off], '\n')) |n| n + 1 else 0;
        const w: Warning = .{
            .file = self.file,
            .offset = off,
            .line = std.mem.count(u8, src[0..off], "\n") + 1,
            .column = off - start + 1,
            .message = message,
        };
        try self.warnings.append(self.a, w);
        if (builtin.is_test or self.dry or self.bundle != null) return;
        self.out.flush() catch {};
        std.debug.print("{s}{s}{d}:{d}: warning: {s}\n", .{ w.file, if (w.file.len > 0) ":" else "", w.line, w.column, w.message });
    }

    pub fn init(a: Allocator, out: *Io.Writer) !Vm {
        const top = try a.create(Scope);
        top.* = .{};
        var vm: Vm = .{ .a = a, .out = out, .top = top };
        const kernel = try a.create(Vocab);
        kernel.* = .{ .name = "kernel" };
        try vm.vocabs.put(a, kernel.name, kernel);
        vm.kernel = kernel;
        vm.current = kernel;
        vm.home = kernel;
        vm.cells = try std.heap.page_allocator.create(Cells);
        errdefer vm.deinit();
        vm.stack = .initBuffer(vm.cells);
        try vm.marks.ensureTotalCapacityPrecise(a, marks_size);
        try vm.ls.ensureTotalCapacityPrecise(a, locals_size);
        try vm.frames.ensureTotalCapacityPrecise(a, max_depth);
        if (std.c.getenv("PASTICHE_JIT")) |v| {
            vm.native = !std.mem.eql(u8, std.mem.span(v), "0");
            if (std.mem.eql(u8, std.mem.span(v), "all")) vm.native_small = true;
        }
        try @import("prims.zig").register(&vm);
        return vm;
    }

    /// Give back what is not on the heap. The rest goes with the heap.
    pub fn deinit(self: *Vm) void {
        std.heap.page_allocator.destroy(self.cells);
    }

    // ---- memory ----

    /// Free what nothing can reach any more, in one go.
    pub fn collect(self: *Vm) Error!void {
        const heap = self.heap orelse return error.Failed;
        const began = prims.nowNs();
        try self.collectPart(heap, .collect);
        self.gc_whole = prims.nowNs() - began;
    }

    /// Let the collector have a turn, if there is something for it to do. Called only
    /// between two operations, where every live value is on a stack or in a frame.
    pub inline fn maybeCollect(self: *Vm) Error!void {
        if (self.heap) |heap| if (heap.used >= heap.due) try self.collectNow(heap);
    }

    /// Apart from `maybeCollect`, which is part of the inner loop.
    noinline fn collectNow(self: *Vm, heap: *Heap) Error!void {
        const what = heap.next(false);
        if (what == .nothing) return;
        const began = prims.nowNs();
        try self.collectPart(heap, what);
        const took = prims.nowNs() - began;
        // a pause is not the running task's doing, so its turn is that much longer. The short
        // turns are part of it: there can be many, and the others would wait for them all
        if (what != .turn and self.running != null) self.slice_end += took;
        auto.collected(self, took);
    }

    /// There is nothing to run until `until`: let the collector use that time, as far as
    /// it will be done by then.
    pub fn idle(self: *Vm, until: i128) Error!void {
        const heap = self.heap orelse return;
        while (true) {
            const need: i128 = switch (heap.next(true)) {
                .nothing => return,
                .turn => 2 * gc_turn,
                .begin, .finish => gc_gap,
                .collect => @max(gc_gap, 2 * self.gc_whole),
            };
            if (until - prims.nowNs() < need) return;
            const what = heap.next(true);
            if (what == .collect) try self.collect() else try self.collectPart(heap, what);
        }
    }

    /// The unused ends of the stacks are cleared first, so what was popped is not kept by
    /// them.
    noinline fn collectPart(self: *Vm, heap: *Heap, what: Heap.Next) Error!void {
        switch (what) {
            .nothing => return,
            .turn => return heap.turn(prims.nowNs() + gc_turn, prims.nowNs),
            .begin, .collect => {
                clearEnds(self);
                for (self.tasks.items) |t| {
                    clearEnds(t);
                    @memset(t.set_aside.unusedCapacitySlice(), .nil);
                }
            },
            // that would have all of them looked at again; what is popped now is kept
            // until the next time
            .finish => {},
        }
        var roots: std.ArrayList([]const u8) = .empty;
        defer roots.deinit(std.heap.page_allocator);
        try roots.append(std.heap.page_allocator, std.mem.asBytes(self));
        const used = self.stack.items.ptr + self.stack.items.len - @as([*]Value, self.cells);
        try roots.append(std.heap.page_allocator, std.mem.sliceAsBytes(self.cells[0..used]));
        try fibers.roots(self, &roots);
        const at = fibers.here(self);
        const other: ?@import("heap.zig").Other = if (at) |x| .{ x[0], x[1] } else null;
        switch (what) {
            .begin => heap.begin(roots.items, other),
            .finish => heap.finish(roots.items, other),
            else => heap.collect(roots.items, other),
        }
    }

    /// Clear what was popped from the stacks of a VM or a task.
    fn clearEnds(of: anytype) void {
        inline for (.{ &of.marks, &of.ls, &of.frames }) |s| {
            const ends = std.mem.sliceAsBytes(s.items.ptr[s.items.len..s.capacity]);
            // they are large and hardly used: past this much that is clear all of it is
            const enough = 64 << 10;
            var at: usize = 0;
            while (at < ends.len) {
                const part = ends[at..@min(ends.len, at + enough)];
                at += part.len;
                if (std.mem.allEqual(u8, part, 0)) break;
                @memset(part, 0);
            }
        }
    }

    // ---- stack helpers ----

    pub fn push(self: *Vm, v: Value) Error!void {
        if (self.stack.items.len == self.stack.capacity) return error.StackOverflow;
        self.stack.appendAssumeCapacity(v);
    }
    pub fn pop(self: *Vm) Error!Value {
        return self.stack.pop() orelse error.StackUnderflow;
    }
    pub fn peek(self: *const Vm) Error!Value {
        const n = self.stack.items.len;
        if (n == 0) return error.StackUnderflow;
        return self.stack.items[n - 1];
    }
    pub fn popInt(self: *Vm) Error!i64 {
        return switch (try self.pop()) {
            .int => |i| i,
            else => error.TypeMismatch,
        };
    }
    pub fn popBool(self: *Vm) Error!bool {
        return switch (try self.pop()) {
            .boolean => |b| b,
            else => error.TypeMismatch,
        };
    }
    pub fn popStr(self: *Vm) Error![]const u8 {
        return switch (try self.pop()) {
            .str => |s| s,
            else => error.TypeMismatch,
        };
    }
    pub fn popQuot(self: *Vm) Error!*Closure {
        return switch (try self.pop()) {
            .quot => |q| q,
            else => error.TypeMismatch,
        };
    }

    // ---- dictionary ----

    /// The word `name` in `vocab`, created (undefined) if it is not there yet.
    pub fn wordIn(self: *Vm, vocab: *Vocab, name: []const u8) !*Word {
        if (vocab.words.get(name)) |w| return w;
        const w = try self.a.create(Word);
        w.* = .{ .name = try self.a.dupe(u8, name) };
        if (coverage.enabled) w.hits = try coverage.counter(vocab.name, name);
        try vocab.words.put(self.a, w.name, w);
        return w;
    }

    /// For defining: the word in the current vocabulary. A word of the same
    /// name further down the search order is shadowed, not redefined.
    pub fn getOrCreateWord(self: *Vm, name: []const u8) !*Word {
        if (self.current.closed) {
            self.err_token = try std.fmt.allocPrint(self.a, "cannot define `{s}`: the vocabulary `{s}` is closed", .{ name, self.current.name });
            return error.Failed;
        }
        const w = try self.wordIn(self.current, name);
        w.private = self.private_mode;
        return w;
    }

    pub fn defImmediate(self: *Vm, name: []const u8, p: Prim) !void {
        const w = try self.wordIn(self.kernel, name);
        w.impl = .{ .immediate = p };
    }

    pub fn defPrim(self: *Vm, name: []const u8, p: Prim) !void {
        const w = try self.wordIn(self.kernel, name);
        w.impl = .{ .prim = p };
    }

    /// a primitive of the current vocabulary, not the kernel
    pub fn defIn(self: *Vm, name: []const u8, p: Prim) !void {
        const w = try self.wordIn(self.current, name);
        w.impl = .{ .prim = p };
    }

    // ---- vocabularies ----

    /// `close: name`
    pub fn closeVocab(self: *Vm, name: []const u8) Error!void {
        const v = try self.findVocab(name);
        v.closed = true;
        // `private` and `immediate` change the last word defined
        self.last_def = null;
    }

    /// The library is in, and closed: from here on definitions are the program's own.
    pub fn enterHome(self: *Vm) Error!void {
        self.kernel.closed = true;
        if (self.vocabs.get("math")) |v| v.closed = true;
        try self.inVocab("user");
        self.home = self.current;
    }

    /// Resolve a name: `vocab/word` goes straight to that vocabulary, as does
    /// `alias/word` for an alias made with `refer`; anything else searches the current
    /// vocabulary, the `use:` order, `user` (but not from inside a module), then the kernel.
    pub fn lookup(self: *const Vm, name: []const u8) ?*Word {
        if (std.mem.indexOfScalar(u8, name, '/')) |i| {
            if (i > 0 and i + 1 < name.len) {
                if (self.aliases.get(name[0..i]) orelse self.vocabs.get(name[0..i])) |v| return v.words.get(name[i + 1 ..]);
            }
        }
        // A vocabulary sees all its own words; `use:` exports only the public ones.
        if (self.current != self.kernel) if (self.current.words.get(name)) |w| return w;
        for (self.order.items) |v| if (v.words.get(name)) |w| if (!w.private) return w;
        // a module means the same whoever uses it
        if (self.modules.items.len == 0 and self.home != self.kernel) if (self.home.words.get(name)) |w| if (!w.private) return w;
        const w = self.kernel.words.get(name) orelse return null;
        return if (!w.private or self.current == self.kernel) w else null;
    }

    fn findVocab(self: *Vm, name: []const u8) Error!*Vocab {
        return self.vocabs.get(name) orelse {
            self.err_token = name;
            return error.UnknownVocab;
        };
    }

    /// `refer name as alias`: make `alias/word` mean `name:word`. It adds
    /// nothing to the search order.
    pub fn referVocab(self: *Vm, name: []const u8, alias: []const u8) Error!void {
        const v = try self.moduleVocab(name);
        // `1/2` must stay a number
        if (std.mem.indexOfScalar(u8, alias, '/') != null or std.fmt.parseInt(i64, alias, 10) != error.InvalidCharacter) {
            self.err_token = alias;
            return error.Syntax;
        }
        try self.aliases.put(self.a, try self.a.dupe(u8, alias), v);
    }

    fn dropFromOrder(self: *Vm, v: *Vocab) void {
        for (self.order.items, 0..) |x, i| if (x == v) {
            _ = self.order.orderedRemove(i);
            return;
        };
    }

    /// `use: name`: search `name` first (after the current vocabulary).
    pub fn useVocab(self: *Vm, name: []const u8) Error!void {
        const v = try self.moduleVocab(name);
        if (v == self.kernel) return; // always searched, always last
        self.dropFromOrder(v);
        try self.warnClashes(v);
        try self.order.insert(self.a, 0, v);
    }

    /// Say which words of `v`, about to be searched first, share a name with a word
    /// already in view.
    fn warnClashes(self: *Vm, v: *Vocab) Error!void {
        const lx = self.lex orelse return;
        if (lx.static) return;
        const own = self.modules.items.len == 0 and self.home != self.kernel and v != self.home;
        var words = v.words.iterator();
        while (words.next()) |e| {
            if (e.value_ptr.*.private) continue;
            const name = e.key_ptr.*;
            for (self.order.items) |other| {
                const had = other.words.get(name) orelse continue;
                if (had.private or had == e.value_ptr.*) continue;
                try self.warn(lx.tok_start, try std.fmt.allocPrint(self.a, "`{s}` of {s} hides `{s}` of {s}", .{ name, v.name, name, other.name }));
                break;
            }
            if (own and self.home.words.contains(name))
                try self.warn(lx.tok_start, try std.fmt.allocPrint(self.a, "`{s}` of {s} is hidden by your own `{s}`", .{ name, v.name, name }));
        }
    }

    /// `unuse: name`: stop searching it. If it is where definitions go, they
    /// go back to the kernel. The kernel itself can't be dropped.
    pub fn unuseVocab(self: *Vm, name: []const u8) Error!void {
        const v = try self.findVocab(name);
        if (v == self.kernel) return error.Syntax;
        self.dropFromOrder(v);
        if (self.current == v) self.current = self.home;
    }

    /// The vocabulary `name`; when there is none yet, the module of that name is loaded:
    /// `music.chords` is the file music/chords.pstc. A module starts with the kernel
    /// alone in view, and its words go into its own vocabulary.
    fn moduleVocab(self: *Vm, name: []const u8) Error!*Vocab {
        for (self.modules.items) |m| if (std.mem.eql(u8, m, name)) {
            self.err_token = try std.fmt.allocPrint(self.a, "modules use one another: {s}, at {s}", .{
                try std.mem.join(self.a, ", ", self.modules.items), name,
            });
            return error.Failed;
        };
        if (self.vocabs.get(name)) |v| {
            try self.warnSkipped(v);
            return v;
        }
        const path = try self.modulePath(name) orelse return self.findVocab(name);
        const files = try basics.locateModule(self, path);
        if (files.zig == null and files.pstc == null) return self.findVocab(name);
        if (self.builders.items.len != 0 or self.braces.items.len != 0) {
            self.err_token = try std.fmt.allocPrint(self.a, "use: {s} loads a file, so it cannot stand inside a definition", .{name});
            return error.Failed;
        }
        const saved = try self.saveVocabs();
        const private = self.private_mode;
        const v = try self.a.create(Vocab);
        v.* = .{ .name = try self.a.dupe(u8, name), .loaded = true };
        try self.vocabs.put(self.a, v.name, v);
        // one that fails leaves nothing, so it can be mended and used again
        errdefer _ = self.vocabs.remove(v.name);
        try self.modules.append(self.a, v.name);
        defer _ = self.modules.pop();
        self.current = v;
        self.order.clearRetainingCapacity();
        self.private_mode = false;
        defer {
            self.private_mode = private;
            self.restoreVocabs(saved);
        }
        // the Zig words first, so the Pastiche beside them can use them
        if (files.zig) |file| try @import("native.zig").load(self, name, file);
        if (files.pstc) |file| try self.load(file.path, file.src);
        return v;
    }

    /// A module's files are not read when its vocabulary is there already, made by `in:`
    /// or built in: say so, once.
    fn warnSkipped(self: *Vm, v: *Vocab) Error!void {
        if (v.loaded or v == self.kernel or v == self.home) return;
        const lx = self.lex orelse return;
        if (lx.static) return;
        const path = try self.modulePath(v.name) orelse return;
        const files = try basics.locateModule(self, path);
        const file = files.pstc orelse files.zig orelse return;
        v.loaded = true;
        try self.warn(lx.tok_start, try std.fmt.allocPrint(self.a, "{s} is not read: there is a vocabulary `{s}` already", .{ file.path, v.name }));
    }

    /// `a.b` as the path a/b, without an extension; null for what cannot name a module
    fn modulePath(self: *Vm, name: []const u8) Error!?[]const u8 {
        var parts = std.mem.splitScalar(u8, name, '.');
        while (parts.next()) |p| {
            if (p.len == 0 or std.mem.indexOfScalar(u8, p, '/') != null) return null;
        }
        const path = try self.a.dupe(u8, name);
        std.mem.replaceScalar(u8, path, '.', '/');
        return path;
    }

    /// `in: name`: define into `name` (created if new).
    pub fn inVocab(self: *Vm, name: []const u8) Error!void {
        if (self.builders.items.len != 0) return error.Syntax;
        if (self.vocabs.get(name)) |v| {
            self.current = v;
            return;
        }
        const v = try self.a.create(Vocab);
        v.* = .{ .name = try self.a.dupe(u8, name) };
        try self.vocabs.put(self.a, v.name, v);
        self.current = v;
    }

    pub fn saveVocabs(self: *Vm) !VocabState {
        return .{ .current = self.current, .order = try self.a.dupe(*Vocab, self.order.items) };
    }

    pub fn restoreVocabs(self: *Vm, st: VocabState) void {
        self.current = st.current;
        self.order.clearRetainingCapacity();
        self.order.appendSliceAssumeCapacity(st.order);
    }

    // ---- execution ----

    /// Run `ops` to completion at the current frame. Re-entrant: it only
    /// drives the frames it pushed.
    fn run(self: *Vm, ops: []const Op) Error!void {
        return self.runCode(&.{ .ops = ops, .nslots = 0 });
    }

    fn runCode(self: *Vm, code: *const Code) Error!void {
        const floor = self.frames.items.len;
        try self.enter(code);
        self.execute(floor) catch |e| {
            self.noteTrace();
            return e;
        };
    }

    /// Take the union `match` is given, push what its arm starts with, and say how far on
    /// that arm is. Every variant needs an arm unless `else` takes the rest.
    pub fn pickArm(self: *Vm, m: *const Match) Error!u32 {
        const x = try self.pop();
        const r = switch (x) {
            .record => |r| if (r.type.is_union) r else return error.TypeMismatch,
            else => return error.TypeMismatch,
        };
        var named: usize = 0;
        var mine: ?Match.Arm = null;
        for (r.type.fields, 0..) |f, i| {
            const arm = for (m.arms) |a| {
                if (a.name.ptr == f.ptr) break a;
            } else null;
            if (arm != null) named += 1 else if (m.other == null) {
                self.err_token = try std.fmt.allocPrint(self.a, "match: no arm for {s}.{s}", .{ r.type.name, f });
                return error.Failed;
            }
            if (i == r.tag) mine = arm;
        }
        if (m.arms.len != named) {
            self.err_token = try std.fmt.allocPrint(self.a, "match: an arm that is no variant of {s}", .{r.type.name});
            return error.Failed;
        }
        const arm = mine orelse {
            try self.push(x);
            return m.other.?;
        };
        if (arm.bound and r.values.len == 0) {
            self.err_token = try std.fmt.allocPrint(self.a, "match: {s}.{s} has no value to name", .{ r.type.name, arm.name });
            return error.Failed;
        }
        for (r.values) |value| try self.push(value);
        return arm.at;
    }

    fn startFor(self: *Vm, slot: u32, stepped: bool) Error!void {
        const step: i64 = if (stepped) try self.popInt() else 1;
        if (step == 0) return error.OutOfRange;
        const limit = try self.popInt();
        const at = self.fp + slot;
        self.ls.items[at] = .{ .int = try self.popInt() };
        self.ls.items[at + 1] = .{ .int = limit };
        self.ls.items[at + 2] = .{ .int = step };
    }

    // ---- blocks: match, if, cond, while, for and loop, up to `end` ----

    /// The body a block goes into. Outside any, one is kept until the block ends. At the
    /// prompt it shares the locals there; in a file it has its own, as a definition does.
    fn blockBody(self: *Vm) Error!*Builder {
        if (self.builders.items.len == 0) {
            const scope = if (self.loading == 0) self.top else blk: {
                const own = try self.a.create(Scope);
                own.* = .{};
                break :blk own;
            };
            try self.builders.append(self.a, .{ .kind = .block, .scope = scope, .braces = self.braces.items.len });
        }
        return &self.builders.items[self.builders.items.len - 1];
    }

    fn openBlock(self: *Vm, block: Block, first: Op) Error!void {
        _ = try self.blockBody();
        try self.emit(first);
        const b = &self.builders.items[self.builders.items.len - 1];
        var open = block;
        open.at = b.ops.items.len - 1;
        open.braces = self.braces.items.len;
        open.test_at = b.ops.items.len;
        try b.blocks.append(self.a, open);
    }

    pub fn openMatch(self: *Vm) Error!void {
        const table = try self.a.create(Match);
        table.* = .{ .arms = &.{}, .other = null };
        try self.openBlock(.{ .kind = .match, .at = 0, .braces = 0, .table = table, .part = .start }, .{ .match = table });
    }

    pub fn openIf(self: *Vm) Error!void {
        try self.openBlock(.{ .kind = .@"if", .at = 0, .braces = 0 }, .{ .branch = .{ .to = 0, .end = 0 } });
        const b = &self.builders.items[self.builders.items.len - 1];
        const open = &b.blocks.items[b.blocks.items.len - 1];
        try open.branches.append(self.a, open.at);
    }

    pub fn openCond(self: *Vm) Error!void {
        // nothing of its own to emit: a jump that goes nowhere holds its place
        try self.openBlock(.{ .kind = .cond, .at = 0, .braces = 0, .part = .start }, .{ .jump = 0 });
    }

    pub fn openWhile(self: *Vm) Error!void {
        try self.openBlock(.{ .kind = .@"while", .at = 0, .braces = 0, .part = .@"test" }, .{ .loop_top = .{ .branch = 0, .end = 0 } });
    }

    /// `if'`, `when'` and `while'`: the block of that name, whose parts are the
    /// quotations that follow. `settle` puts in a `call` and the divider after each.
    pub fn openGiven(self: *Vm, word: @FieldType(Given, "word")) Error!void {
        switch (word) {
            .@"if", .when => try self.openIf(),
            .@"while" => {
                try self.openWhile();
                try self.emitKernel("dup");
            },
        }
        const b = &self.builders.items[self.builders.items.len - 1];
        b.blocks.items[b.blocks.items.len - 1].given = .{ .word = word, .from = b.ops.items.len };
    }

    fn emitKernel(self: *Vm, name: []const u8) Error!void {
        try self.emit(.{ .call = self.kernel.words.get(name).? });
    }

    /// The innermost block, if it is one of those and nothing in it is half read.
    fn givenBlock(self: *Vm) ?*Block {
        if (self.builders.items.len == 0 or self.data.open.items.len != 0) return null;
        const b = &self.builders.items[self.builders.items.len - 1];
        if (b.blocks.items.len == 0) return null;
        const open = &b.blocks.items[b.blocks.items.len - 1];
        return if (open.given != null and open.braces == self.braces.items.len) open else null;
    }

    /// After each piece of source: has a quotation that `if'` or its kin waits for been read?
    /// The one that ends a block may itself be what a block around it waits for.
    fn settle(self: *Vm) Error!void {
        while (self.givenBlock()) |open| {
            const b = &self.builders.items[self.builders.items.len - 1];
            const g = &open.given.?;
            if (b.ops.items.len == g.from) return;
            try self.emitKernel("call");
            g.count += 1;
            // closing the block ends it, and may run it: nothing of it is read after that
            if (g.word == .when or g.count == 2) {
                try self.divide("end");
                continue;
            }
            try self.divide(if (g.word == .@"if") "|" else "?");
            g.from = b.ops.items.len;
        }
    }

    /// A word that stands directly in `if'` or its kin, where a quotation is wanted.
    fn givenWord(self: *Vm, g: Given, w: []const u8) Error!bool {
        for ([_][]const u8{ "end", "|", "?", "]", "}", "to" }) |no| if (std.mem.eql(u8, w, no)) return self.badBlock(g.form());
        return false;
    }

    /// `loop name value ... | test ? | step | body end`: each value is one word, and the
    /// step leaves a new one for each name, in order
    pub fn openLoop(self: *Vm) Error!void {
        const form = "loop: it is written `loop i 0 | test ? | step | body end`";
        const lx = self.lex orelse return error.Syntax;
        _ = try self.blockBody();
        var names: std.ArrayList(u32) = .empty;
        while (true) {
            const name = try self.nextWordToken();
            if (std.mem.eql(u8, name, "|")) break;
            const name_at = lx.tok_start;
            const value = (try lx.next(self.a)) orelse return self.badBlock(form);
            if (value == .word and std.mem.eql(u8, value.word, "|")) return self.badBlock("loop: each name takes one starting value");
            try self.feed(value);
            errdefer lx.tok_start = name_at;
            try self.bindLocal(name, name_at);
            try names.append(self.a, self.currentScope().find(name).?);
        }
        if (names.items.len == 0) return self.badBlock(form);
        try self.openBlock(.{ .kind = .loop, .at = 0, .braces = 0, .part = .@"test", .names = names }, .{ .loop_top = .{ .branch = 0, .end = 0 } });
    }

    /// `for name =>`, or `+for name =>` with a step
    pub fn openFor(self: *Vm, stepped: bool) Error!void {
        const lx = self.lex.?;
        const name = try self.nextWordToken();
        const name_at = lx.tok_start;
        const arrow = try self.nextWordToken();
        if (!std.mem.eql(u8, arrow, "=>")) return self.badBlock("for: it is written `0 10 for i => ... end`");

        const body = try self.blockBody();
        // three slots no program can name, apart for each loop inside another
        var depth: usize = 0;
        for (body.blocks.items) |x| {
            if (x.kind != .@"for") continue;
            depth += 1;
            // the inner loop would change what the outer one calls it
            if (std.mem.eql(u8, x.index, name) and !std.mem.eql(u8, name, "_")) return self.badBlock("for: the loop around this one has that name");
        }
        var slot: u32 = 0;
        for (0..3) |i| {
            const hidden = try std.fmt.allocPrint(self.a, " for {d} {d}", .{ depth, i });
            const got = try body.scope.declare(self.a, hidden);
            if (i == 0) slot = got;
        }
        try self.growTop(body.scope);
        try self.openBlock(.{ .kind = .@"for", .at = 0, .braces = 0, .slot = slot, .index = name }, .{ .for_start = .{ .slot = slot, .stepped = stepped } });
        try self.emit(.{ .for_next = .{ .slot = slot, .exit = 0 } });
        errdefer lx.tok_start = name_at;
        try self.bindLocal(name, name_at);
    }

    /// The top frame grows as its locals are declared.
    fn growTop(self: *Vm, scope: *const Scope) Error!void {
        if (scope != self.top) return;
        while (self.ls.items.len < self.top.names.items.len) {
            if (self.ls.items.len == self.ls.capacity) return error.StackOverflow;
            self.ls.appendAssumeCapacity(.nil);
        }
    }

    /// Inside a block: is `w` one of the words that divide it? If so it is dealt with.
    fn blockWord(self: *Vm, w: []const u8) Error!bool {
        if (self.builders.items.len == 0) return false;
        const b = &self.builders.items[self.builders.items.len - 1];
        if (b.blocks.items.len == 0) return false;
        const open = &b.blocks.items[b.blocks.items.len - 1];
        if (self.braces.items.len != open.braces) return false;
        if (open.given) |g| return self.givenWord(g, w);
        return self.divideBlock(b, open, w);
    }

    /// The divider `w` in the innermost block, put there by the compiler.
    fn divide(self: *Vm, w: []const u8) Error!void {
        const b = &self.builders.items[self.builders.items.len - 1];
        _ = try self.divideBlock(b, &b.blocks.items[b.blocks.items.len - 1], w);
    }

    fn divideBlock(self: *Vm, b: *Builder, open: *Block, w: []const u8) Error!bool {
        if (std.mem.eql(u8, w, "end")) {
            try self.closeBlock(b);
            return true;
        }
        const bar = std.mem.eql(u8, w, "|");
        const ask = std.mem.eql(u8, w, "?");
        // the dividers these blocks had before
        if (open.kind != .@"for" and open.kind != .loop) {
            if (std.mem.eql(u8, w, "else")) return self.badBlock("`else` is now `|` in `if`, and `| _` in `cond` and `match`");
            if (std.mem.eql(u8, w, "when")) return self.badBlock("cond: an arm is now `| test ? ...`");
            if (std.mem.eql(u8, w, "=>")) return self.badBlock("a test or an arm now ends with `?`");
        }
        // `_` right after the `|` of a `cond`: the arm for everything else
        if (open.kind == .cond and open.part == .@"test" and b.ops.items.len == open.test_at and std.mem.eql(u8, w, "_")) {
            open.part = .other;
            return true;
        }
        if (!bar and !ask) return false;
        const tested = open.part == .@"test" and b.ops.items.len > open.test_at;
        switch (open.kind) {
            .match => {
                if (ask) return self.badBlock("match: an arm is `| :variant ? ...` or `| _ ...`");
                try self.armHeader(b, open);
            },
            .@"if" => {
                if (ask) return self.badBlock("if: it is written `flag if ... | ... end`");
                if (open.part == .other) return self.badBlock("if: two `|`");
                try open.jumps.append(self.a, b.ops.items.len);
                try self.emit(.{ .jump = 0 });
                b.ops.items[open.at].branch.to = @intCast(b.ops.items.len - open.at - 1);
                open.part = .other;
            },
            .cond => {
                const form = "cond: an arm is `| test ? ...`";
                if (ask) {
                    if (!tested) return self.badBlock(form);
                    try open.branches.append(self.a, b.ops.items.len);
                    try self.emit(.{ .branch = .{ .to = 0, .end = 0 } });
                    open.part = .body;
                    return true;
                }
                switch (open.part) {
                    .@"test" => return self.badBlock(form),
                    .other => return self.badBlock("cond: `| _` comes last"),
                    .start => if (b.ops.items.len != open.at + 1) return self.badBlock("cond: `| test ? ...` comes right after `cond`"),
                    else => {
                        // the arm before this one goes on at the end
                        try open.jumps.append(self.a, b.ops.items.len);
                        try self.emit(.{ .jump = 0 });
                        const last = open.branches.getLast();
                        b.ops.items[last].branch.to = @intCast(b.ops.items.len - last - 1);
                    },
                }
                open.part = .@"test";
                open.test_at = b.ops.items.len;
            },
            .@"while" => {
                if (!ask or !tested) return self.badBlock("while: it is written `while test ? ... end`");
                try open.branches.append(self.a, b.ops.items.len);
                try self.emit(.{ .branch = .{ .to = 0, .end = 0 } });
                open.part = .body;
            },
            .loop => {
                const form = "loop: it is written `loop i 0 | test ? | step | body end`";
                if (ask) {
                    if (!tested) return self.badBlock(form);
                    try open.branches.append(self.a, b.ops.items.len);
                    try self.emit(.{ .branch = .{ .to = 0, .end = 0 } });
                    open.part = .tested;
                } else if (open.part == .tested and b.ops.items.len == open.branches.items[0] + 1) {
                    open.part = .step;
                    open.step_at = b.ops.items.len;
                } else if (open.part == .step) {
                    // the step runs after the body, so it is set aside until the `end`
                    open.step_ops = try self.a.dupe(Op, b.ops.items[open.step_at..]);
                    open.step_lines = try self.a.dupe(u32, b.lines.items[open.step_at..]);
                    b.ops.shrinkRetainingCapacity(open.step_at);
                    b.lines.shrinkRetainingCapacity(open.step_at);
                    open.part = .body;
                } else return self.badBlock(form);
            },
            .@"for" => return self.badBlock("for: it is written `0 10 for i => ... end`"),
        }
        return true;
    }

    /// What follows the `|` of a `match`: `:variant ?`, `:variant name ?` or `_`.
    fn armHeader(self: *Vm, b: *Builder, m: *Block) Error!void {
        const form = "match: an arm is `| :variant ? ...`, `| :variant name ? ...` or `| _ ...`";
        const lx = self.lex.?;
        const w = try self.nextWordToken();
        const other = std.mem.eql(u8, w, "_");
        if (!other and !(w.len > 1 and w[0] == ':')) return self.badBlock(form);
        var name: ?[]const u8 = null;
        var name_at: usize = 0;
        if (!other) {
            const next = try self.nextWordToken();
            if (!std.mem.eql(u8, next, "?")) {
                name = next;
                name_at = lx.tok_start;
                if (!std.mem.eql(u8, try self.nextWordToken(), "?")) return self.badBlock(form);
            }
        }

        if (m.part == .start) {
            if (b.ops.items.len != m.at + 1) return self.badBlock("match: the first arm comes right after `match`");
            m.part = .body;
        } else {
            try m.jumps.append(self.a, b.ops.items.len);
            try self.emit(.{ .jump = 0 });
        }
        const at: u32 = @intCast(b.ops.items.len - m.at - 1);
        if (other) {
            if (m.other != null) return self.badBlock("match: two `_` arms");
            m.other = at;
        } else {
            const variant = try self.intern(w[1..]);
            for (m.arms.items) |a| if (a.name.ptr == variant.ptr) return self.badBlock("match: two arms for one variant");
            try m.arms.append(self.a, .{ .name = variant, .at = at, .bound = name != null });
        }
        if (name) |n| {
            errdefer lx.tok_start = name_at;
            try self.bindLocal(n, name_at);
        }
    }

    fn closeBlock(self: *Vm, b: *Builder) Error!void {
        var open = b.blocks.pop().?;
        const ops = &b.ops;
        switch (open.kind) {
            .match => {
                if (open.arms.items.len == 0 and open.other == null) return self.badBlock("match without an arm: `| :variant ? ...`");
                open.table.?.* = .{ .arms = try open.arms.toOwnedSlice(self.a), .other = open.other, .end = @intCast(ops.items.len - open.at - 1) };
            },
            .cond => {
                if (open.part == .@"test" or open.branches.items.len == 0) return self.badBlock("cond: an arm is `| test ? ...`");
            },
            .@"while" => {
                if (open.part == .@"test") return self.badBlock("while: it is written `while test ? ... end`");
                try self.emit(.{ .back = @intCast(ops.items.len - open.at) });
                const branch = open.branches.items[0];
                ops.items[open.at].loop_top = .{ .branch = @intCast(branch - open.at - 1), .end = @intCast(ops.items.len - open.at - 1) };
            },
            .@"for" => {
                const next = open.at + 1;
                try self.emit(.{ .for_back = .{ .slot = open.slot, .back = @intCast(ops.items.len + 1 - next) } });
                ops.items[next].for_next.exit = @intCast(ops.items.len - next - 1);
            },
            .loop => {
                if (open.part != .body) return self.badBlock("loop: it is written `loop i 0 | test ? | step | body end`");
                // body, step, the new values into their names, and round again
                try ops.appendSlice(self.a, open.step_ops);
                try b.lines.appendSlice(self.a, open.step_lines);
                var i = open.names.items.len;
                while (i > 0) {
                    i -= 1;
                    try self.emit(.{ .local_set = open.names.items[i] });
                }
                try self.emit(.{ .back = @intCast(ops.items.len - open.at) });
                const branch = open.branches.items[0];
                ops.items[open.at].loop_top = .{ .branch = @intCast(branch - open.at - 1), .end = @intCast(ops.items.len - open.at - 1) };
            },
            .@"if" => {},
        }
        for (open.branches.items) |at| {
            const branch = &ops.items[at].branch;
            branch.end = @intCast(ops.items.len - at - 1);
            // one with nothing after it goes to the end
            if (branch.to == 0) branch.to = branch.end;
        }
        for (open.jumps.items) |j| ops.items[j] = .{ .jump = @intCast(ops.items.len - j - 1) };
        if (b.kind == .block and b.blocks.items.len == 0) {
            const code = try self.a.create(Code);
            code.* = .{ .ops = ops.items, .nslots = if (b.scope == self.top) 0 else @intCast(b.scope.names.items.len) };
            _ = self.builders.pop();
            // only read, so nothing of it runs
            if (self.dry) return;
            try self.checkBrackets("end", code);
            if (self.auto != null) auto.start(self);
            if ((self.auto != null and auto.wanted(self, code)) or !jit.block(self, code)) try self.runCode(code) else if (self.auto != null) auto.ranBlock(self, code);
        }
    }

    fn badBlock(self: *Vm, why: []const u8) Error {
        self.err_token = why;
        return error.Syntax;
    }

    /// Note the chain of definitions that was running, innermost first, and what was left
    /// on the stack. Nothing is noted for an error outside any definition.
    pub fn noteTrace(self: *Vm) void {
        if (self.trace_note.len > 0) return;
        self.trace_note = self.traceText() catch return;
    }

    /// The line of the token last read.
    fn line(self: *Vm) u32 {
        const lx = self.lex orelse return 0;
        const at = &self.line_at;
        if (at.src != lx.src.ptr) at.* = .{ .src = lx.src.ptr };
        const off = @min(lx.tok_start, lx.src.len);
        if (off >= at.off) {
            at.line += @intCast(std.mem.count(u8, lx.src[at.off..off], "\n"));
        } else at.line -= @intCast(std.mem.count(u8, lx.src[off..at.off], "\n"));
        at.off = off;
        return at.line;
    }

    fn traceText(self: *Vm) ![]const u8 {
        // each body that was running, and how far it had come
        const Step = struct { code: *const Code, at: usize };
        var chain: std.ArrayList(Step) = .empty;
        if (self.failed) |f| if (f.body) |b| if (b.name.len > 0) try chain.append(self.a, .{ .code = b, .at = b.ops.len });
        var n = self.frames.items.len;
        while (n > 0) {
            n -= 1;
            const f = &self.frames.items[n];
            if (f.kind == .code and f.a.code.name.len > 0) try chain.append(self.a, .{ .code = f.a.code, .at = f.ip });
        }
        if (chain.items.len == 0) return "";

        var aw: Io.Writer.Allocating = .init(self.a);
        const w = &aw.writer;
        try w.writeAll("  in ");
        if (self.failed) |f| try w.print("{s} \u{2190} ", .{f.word});
        var i: usize = 0;
        var shown: usize = 0;
        while (i < chain.items.len) : (shown += 1) {
            const code = chain.items[i].code;
            const at = chain.items[i].at;
            var same: usize = 1;
            while (i + same < chain.items.len and chain.items[i + same].code == code) same += 1;
            if (shown > 0) try w.writeAll(" \u{2190} ");
            if (shown == 8) {
                try w.writeAll("...");
                break;
            }
            if (code.quote) try w.writeAll("'( ) in ");
            try w.writeAll(code.name);
            if (same > 1) try w.print(" (x{d})", .{same});
            if (code.file.len > 0 and at > 0 and at <= code.lines.len) try w.print(" ({s}:{d})", .{ code.file, code.lines[at - 1] });
            i += same;
        }
        const values = self.stack.items;
        if (values.len > 0) {
            try w.writeAll("\n  stack: ");
            if (values.len > 8) try w.writeAll("... ");
            for (values[values.len -| 8..]) |v| {
                try writeValue(w, v, true);
                try w.writeByte(' ');
            }
        }
        return std.mem.trimEnd(u8, aw.written(), " ");
    }

    /// Run the frames above `floor`.
    fn execute(self: *Vm, floor: usize) Error!void {
        const outside = self.floor;
        self.floor = floor;
        defer self.floor = outside;
        return self.loop(floor);
    }

    /// Go on with the native code a task had stopped in, or if it gives up with `code`.
    noinline fn goOn(self: *Vm, code: *const Code) Error!void {
        self.popFrame();
        const f = self.running.?.fiber.?;
        const ran = if (f.gear != null) gear.proceed(self) catch |e| return self.failure(f.word, null, e) else jit.proceed(self);
        switch (ran) {
            .done => {
                try self.maybeCollect();
                _ = try tasks_mod.interrupt(self);
            },
            .stopped => try tasks_mod.stopNative(self, code),
            .no => try self.enter(code),
        }
    }

    noinline fn timeUp(self: *Vm, f: *const Frame) Error!void {
        // a call timed for `auto-zig`
        if (f.ip == 1) auto.ended(self) else {
            const ns: f64 = @floatFromInt(@as(i64, @truncate(prims.nowNs())) - f.b.n);
            self.out.print("{d:.3} ms\n", .{ns / std.time.ns_per_ms}) catch return error.Failed;
        }
        self.popFrame();
    }

    /// Once round a loop: true if the task is to stop here.
    noinline fn goneRound(self: *Vm) Error!bool {
        if (self.auto != null) auto.look(self, null);
        return self.running != null and try tasks_mod.interrupt(self);
    }

    /// The inner loop. What is seldom needed is kept out of it, in functions of its own:
    /// it is sensitive to how much there is to keep in registers. All call state lives in `self.frames`, so nothing here
    /// recurses: calling a word pushes a frame, finishing one pops it.
    noinline fn loop(self: *Vm, floor: usize) align(64) Error!void {
        const frames = &self.frames;
        outer: while (frames.items.len > floor) {
            const f = &frames.items[frames.items.len - 1];
            switch (f.kind) {
                .code => {
                    // Run this frame's ops from locals; `f.ip` is written back
                    // only when a call may push another frame.
                    const ops = f.a.code.ops;
                    const depth = frames.items.len;
                    var ip = f.ip;
                    if (self.watch) |watch| watch.enter(f.a.code);
                    while (ip < ops.len) {
                        const op = ops[ip];
                        if (self.watch) |watch| try watch.before(self, f.a.code, ip);
                        ip += 1;
                        switch (op) {
                            .push => |v| try self.push(v),
                            .@"try" => switch (try self.peek()) {
                                .@"error" => ip = @intCast(ops.len),
                                .ok => self.stack.items.len -= 1,
                                else => {},
                            },
                            .call => |w| {
                                if (coverage.enabled) w.hits.* += 1;
                                f.ip = ip;
                                const body = f.a.code;
                                // the last call of a body: the frame goes first, so a
                                // word that ends by calling itself runs in constant depth
                                const tail = ip == ops.len or
                                    (ops[ip] == .jump and ip + 1 + ops[ip].jump == ops.len);
                                if (tail) self.popFrame();
                                switch (w.impl) {
                                    .prim => |p| {
                                        p(self) catch |e| return self.failure(w, if (tail) body else null, depthError(e));
                                        if (too_deep) return self.failure(w, if (tail) body else null, depthError(error.TooDeep));
                                        if (self.watch) |watch| watch.after(body);
                                        // call/if/times/while push a frame
                                        if (tail or frames.items.len != depth) continue :outer;
                                    },
                                    // defined words and closures always push one
                                    else => {
                                        self.callWord(w) catch |e| return self.failure(w, if (tail) body else null, e);
                                        try self.maybeCollect();
                                        if (tail and self.running != null) _ = try tasks_mod.interrupt(self);
                                        continue :outer;
                                    },
                                }
                            },
                            .local_get => |i| try self.push(self.ls.items[self.fp + i]),
                            .local_set => |i| {
                                const v = try self.pop();
                                self.ls.items[self.fp + i] = v;
                            },
                            .jump => |n| ip += n,
                            .branch => |x| {
                                if (!try self.popBool()) ip += x.to;
                            },
                            .loop_top => {},
                            .for_start => |x| try self.startFor(x.slot, x.stepped),
                            .for_next => |x| {
                                const at = self.fp + x.slot;
                                const i = self.ls.items[at].int;
                                const limit = self.ls.items[at + 1].int;
                                if (if (self.ls.items[at + 2].int > 0) i >= limit else i <= limit) {
                                    ip += x.exit;
                                } else try self.push(.{ .int = i });
                            },
                            // going round again is where a long loop lets go of memory
                            // and of the processor
                            .back, .for_back => {
                                if (op == .back) {
                                    ip -= op.back;
                                } else {
                                    const at = self.fp + op.for_back.slot;
                                    // a step past the largest number ends the loop
                                    self.ls.items[at].int = std.math.add(i64, self.ls.items[at].int, self.ls.items[at + 2].int) catch blk: {
                                        break :blk self.ls.items[at + 1].int;
                                    };
                                    ip -= op.for_back.back;
                                }
                                f.ip = ip;
                                try self.maybeCollect();
                                if (self.rounds and try self.goneRound()) continue :outer;
                            },
                            .match => |m| ip += self.pickArm(m) catch |e| {
                                f.ip = ip;
                                return self.failure(self.kernel.words.get("match").?, f.a.code, e);
                            },
                        }
                    }
                    self.popFrame();
                },
                // `time`: what it timed has come to its end
                .timed => try self.timeUp(f),
                .native => try self.goOn(f.a.code),
                // `yield` or `sleep`: the task stops here, to be resumed (tasks.zig)
                .pause => {
                    self.popFrame();
                    return;
                },
            }
        }
    }

    /// Keep the word an error came from, the innermost when they nest.
    fn failure(self: *Vm, w: *const Word, body: ?*const Code, e: Error) Error {
        if (self.failed == null) self.failed = .{ .word = w.name, .body = body };
        return e;
    }

    /// A walk that went too deep answers something; that is the error to report, not
    /// what came of the answer.
    fn depthError(e: Error) Error {
        if (!too_deep) return e;
        too_deep = false;
        return error.TooDeep;
    }

    /// Stop the running task once the primitive that asks has returned.
    pub fn pushPause(self: *Vm) Error!void {
        try self.pushFrame(.{ .kind = .pause });
    }

    /// Go on with a task's frames until it stops or ends.
    pub fn resumeFrames(self: *Vm) Error!void {
        try self.execute(0);
    }

    pub inline fn pushFrame(self: *Vm, f: Frame) Error!void {
        if (self.frames.items.len == self.frames.capacity) return error.CallDepth;
        self.frames.appendAssumeCapacity(f);
    }

    inline fn popFrame(self: *Vm) void {
        const f = &self.frames.items[self.frames.items.len - 1];
        if (f.locals) {
            self.ls.shrinkRetainingCapacity(f.base);
            self.fp = f.saved_fp;
        }
        self.frames.items.len -= 1;
    }

    /// Never taken into `loop`, which it would slow down.
    pub noinline fn callWord(self: *Vm, w: *Word) align(64) Error!void {
        if (coverage.enabled) w.hits.* += 1;
        switch (w.impl) {
            .undefined => {
                self.err_token = w.name;
                return error.UndefinedWord;
            },
            .prim => |p| {
                p(self) catch |e| return depthError(e);
                if (too_deep) return depthError(error.TooDeep);
            },
            .immediate => {
                self.err_token = w.name;
                return error.Syntax;
            },
            .code => |c| {
                if (self.auto != null) return self.callCharged(w, c);
                if (w.gear) |g| switch (try gear.run(self, w, g)) {
                    .done => return,
                    .stopped => return tasks_mod.stopNative(self, c),
                    .no => {},
                };
                // a debugger and coverage need to see each op go by
                if (self.native and !coverage.enabled and self.watch == null) switch (jit.call(self, w)) {
                    .done => return,
                    .stopped => return tasks_mod.stopNative(self, c),
                    .no => {},
                };
                if (w.lazy) |x| if (lazies.other(self, x, c)) |o| return self.callWord(o);
                try self.enter(c);
            },
            .closure => |c| try self.callClosure(c),
        }
    }

    /// `callWord` while busy words are looked for: the same, with the time it takes noted.
    noinline fn callCharged(self: *Vm, w: *Word, c: *const Code) Error!void {
        auto.before(self, w);
        if (w.gear) |g| if (auto.side(self, w) == .any) switch (try gear.run(self, w, g)) {
            .done => return auto.look(self, null),
            .stopped => return tasks_mod.stopNative(self, c),
            .no => {},
        };
        if (self.native and !coverage.enabled and self.watch == null) switch (jit.call(self, w)) {
            .done => return auto.look(self, w),
            .stopped => return tasks_mod.stopNative(self, c),
            .no => {},
        };
        if (w.lazy) |x| if (lazies.other(self, x, c)) |o| return self.callWord(o);
        try self.enter(c);
    }

    /// Schedule a closure: its frame runs next, before the caller resumes.
    pub fn callClosure(self: *Vm, cl: *Closure) Error!void {
        for (cl.curried) |v| try self.push(v);
        try self.enter(cl.code);
    }

    pub fn callValue(self: *Vm, v: Value) Error!void {
        switch (v) {
            .quot => |q| try self.callClosure(q),
            else => return error.TypeMismatch,
        }
    }

    /// Run `w` now, to its end: for a primitive that needs what it gives.
    pub fn call(self: *Vm, w: *Word) Error!void {
        const floor = self.frames.items.len;
        try self.callWord(w);
        try self.execute(floor);
    }

    /// Run `cl` now, to its end: for a primitive that needs its result.
    pub fn apply(self: *Vm, cl: *Closure) Error!void {
        const floor = self.frames.items.len;
        try self.callClosure(cl);
        try self.execute(floor);
    }

    /// Schedule `q`, and after it the time it took.
    pub fn timed(self: *Vm, q: *Closure) Error!void {
        try self.pushFrame(.{ .kind = .timed, .b = .{ .n = @truncate(prims.nowNs()) }, .a = .{ .q = q } });
        try self.callClosure(q);
    }

    /// Push a frame for `code`, reserving its locals.
    fn enter(self: *Vm, code: *const Code) Error!void {
        if (code.nslots == 0) return self.pushFrame(.{ .a = .{ .code = code } });
        const base = self.ls.items.len;
        if (self.ls.capacity - base < code.nslots) return error.StackOverflow;
        try self.pushFrame(.{
            .a = .{ .code = code },
            .locals = true,
            .base = @intCast(base),
            .saved_fp = @intCast(self.fp),
        });
        self.ls.appendNTimesAssumeCapacity(.nil, code.nslots);
        self.fp = base;
    }

    // ---- compiler ----

    /// Evaluate source text. State (open definitions) survives between calls,
    /// so the REPL can take a definition over several lines.
    pub fn eval(self: *Vm, src: []const u8) Error!void {
        return self.evalWith(.{ .src = src });
    }

    /// `eval` for a source that stays in memory: `help` points into it.
    pub fn evalStatic(self: *Vm, src: []const u8) Error!void {
        return self.evalWith(.{ .src = src, .static = true });
    }

    fn evalWith(self: *Vm, start: Lexer) Error!void {
        var lx = start;
        const src = lx.src;
        const prev = self.lex;
        self.lex = &lx;
        defer self.lex = prev;
        const said = self.said;
        self.said = 0;
        defer self.said = said;
        errdefer {
            self.err_src = src;
            self.err_offset = lx.tok_start;
        }
        while (try lx.next(self.a)) |tok| try self.feed(tok);
        // a definition that goes on in the next input
        if (self.def_word != null) {
            try self.def_text.appendSlice(self.a, src[@min(self.def_from, src.len)..]);
            try self.def_text.append(self.a, '\n');
            self.def_from = 0;
        }
    }

    /// `load`: run a file's source inside the program that asks for it. Its `use:` and
    /// `in:` end with it.
    pub fn load(self: *Vm, path: []const u8, src: []const u8) Error!void {
        if (self.loading >= max_loading) {
            self.err_token = "load: files load one another too deeply";
            return error.CallDepth;
        }
        const saved = try self.saveVocabs();
        const dir = self.dir;
        const file = self.file;
        self.file = path;
        const private = self.private_mode;
        const open = .{ self.builders.items.len, self.braces.items.len, self.data.open.items.len };
        self.dir = std.fs.path.dirname(path) orelse "";
        self.loading += 1;
        defer {
            self.loading -= 1;
            self.dir = dir;
            self.file = file;
            self.private_mode = private;
            self.restoreVocabs(saved);
        }
        errdefer {
            self.builders.shrinkRetainingCapacity(open[0]);
            self.braces.shrinkRetainingCapacity(open[1]);
            self.data.open.shrinkRetainingCapacity(open[2]);
        }
        errdefer |e| if (e != error.Quit and self.load_note.len == 0) self.noteLoad(path, src);
        try self.eval(src);
        if (self.builders.items.len != open[0] or self.braces.items.len != open[1] or self.data.open.items.len != open[2]) {
            self.err_token = "unterminated definition, quotation or bracket";
            return error.Syntax;
        }
    }

    fn noteLoad(self: *Vm, path: []const u8, src: []const u8) void {
        const off = @min(self.err_offset, src.len);
        const ln = std.mem.count(u8, src[0..off], "\n") + 1;
        const col = off - (if (std.mem.lastIndexOfScalar(u8, src[0..off], '\n')) |n| n + 1 else 0) + 1;
        self.load_note = std.fmt.allocPrint(self.a, "  in {s}:{d}:{d}", .{ path, ln, col }) catch "";
    }

    /// True while a `:`, `'(` or bracket is still open.
    pub fn incomplete(self: *const Vm) bool {
        return self.builders.items.len != 0 or self.data.open.items.len != 0 or self.braces.items.len != 0;
    }

    /// Drop what a refused text left half done, keeping the stack as high as `height`.
    pub fn abandon(self: *Vm, height: usize) void {
        self.failed = null;
        self.trace_note = "";
        if (self.def_word) |word| self.restoreDef(word);
        self.def_word = null;
        self.stack.shrinkRetainingCapacity(@min(self.stack.items.len, height));
        self.marks.clearRetainingCapacity();
        self.frames.clearRetainingCapacity();
        self.fp = 0;
    }

    /// Note where a word or type came from. `text` is a copy that stays.
    pub fn noteDefined(self: *Vm, word: *Word, text: []const u8) void {
        word.source = text;
        word.file = self.file;
        word.line = self.line();
        const prelude = if (self.lex) |lx| lx.static else false;
        if (!prelude and word.seq == 0) {
            self.defined += 1;
            word.seq = self.defined;
        }
    }

    pub fn noteType(self: *Vm, name: []const u8, text: []const u8) Error!void {
        const copy = try self.a.dupe(u8, text);
        for (self.type_sources.items) |*t| if (std.mem.eql(u8, t.name, name)) {
            t.text = copy;
            return;
        };
        try self.type_sources.append(self.a, .{ .name = name, .text = copy });
    }

    /// Drop half-compiled state and the stacks after an error.
    pub fn reset(self: *Vm) void {
        self.failed = null;
        self.trace_note = "";
        self.builders.clearRetainingCapacity();
        self.braces.clearRetainingCapacity();
        self.data.open.clearRetainingCapacity();
        if (self.def_word) |word| self.restoreDef(word);
        self.def_word = null;
        self.private_mode = false;
        self.stack.clearRetainingCapacity();
        self.marks.clearRetainingCapacity();
        self.ls.shrinkRetainingCapacity(@min(self.ls.items.len, self.top.names.items.len));
        self.fp = 0;
        self.frames.clearRetainingCapacity();
        self.tasks.clearRetainingCapacity();
        self.load_note = "";
        self.order.clearRetainingCapacity();
        self.current = self.home;
    }

    fn currentScope(self: *Vm) *Scope {
        if (self.builders.items.len == 0) return self.top;
        return self.builders.items[self.builders.items.len - 1].scope;
    }

    /// Append to the open body, or (at top level) run immediately.
    /// A word that stands for one not made, when the source is only read.
    pub fn stub(self: *Vm, word: *Word) Error!void {
        const code = try self.a.create(Code);
        code.* = .{ .ops = try self.a.dupe(Op, &.{.{ .push = .nil }}), .nslots = 0 };
        word.impl = .{ .code = code };
    }

    pub fn emit(self: *Vm, op: Op) Error!void {
        if (self.builders.items.len == 0) {
            if (self.dry) return self.readTop(op);
            if (op == .call) if (self.marks.getLastOrNull()) |mark| if (self.mayTakeBelow(op.call, self.stack.items.len -| mark)) {
                try self.checkBrackets(op.call.name, &.{ .ops = &.{op}, .nslots = 0 });
            };
            try self.run(&.{op});
            // where that could not be seen before it ran
            if (self.marks.getLastOrNull()) |mark| if (self.stack.items.len < mark) return error.StackUnderflow;
            return;
        }
        const b = &self.builders.items[self.builders.items.len - 1];
        try b.ops.append(self.a, op);
        try b.lines.append(self.a, self.line());
    }

    /// What stands outside definitions, when the source is only read. Nothing runs but
    /// what tells which words there are.
    fn readTop(self: *Vm, op: Op) Error!void {
        switch (op) {
            .push => |v| if (v == .str) {
                self.dry_string = v.str;
            },
            .call => |w| {
                if (self.kernel.words.get(w.name) != w) return;
                const is = struct {
                    fn f(name: []const u8, comptime any: []const []const u8) bool {
                        inline for (any) |x| if (std.mem.eql(u8, name, x)) return true;
                        return false;
                    }
                }.f;
                if (is(w.name, &.{ "require", "load" })) {
                    if (self.dry_string) |s| try self.run(&.{ .{ .push = .{ .str = s } }, op });
                } else if (is(w.name, &.{ "private", "<private", "private>", "immediate" })) {
                    try self.run(&.{op});
                } else if (is(w.name, &.{"constant"})) {
                    const word = try self.getOrCreateWord(try self.nextWordToken());
                    try self.stub(word);
                    word.file = self.file;
                    word.line = self.line();
                }
            },
            else => {},
        }
    }

    fn feed(self: *Vm, tok: Token) Error!void {
        if (self.data.open.items.len != 0) {
            try data_lists.feed(self, tok);
        } else switch (tok) {
            .string => |s| try self.emit(.{ .push = .{ .str = s } }),
            .word => |w| return self.feedWord(w),
        }
        try self.settle();
    }

    pub fn nextWordToken(self: *Vm) Error![]const u8 {
        const lx = self.lex.?;
        const t = (try lx.next(self.a)) orelse return error.Syntax;
        return switch (t) {
            .word => |w| w,
            else => error.Syntax,
        };
    }

    /// Syntax is words too: an immediate word found in the search order runs
    /// now, while compiling, instead of being compiled as a call. Then come
    /// locals, ordinary words, and numbers.
    fn feedWord(self: *Vm, w: []const u8) Error!void {
        try self.readWord(w);
        try self.settle();
    }

    fn readWord(self: *Vm, w: []const u8) Error!void {
        self.err_token = w;
        if (try self.blockWord(w)) return;
        if (try self.fieldWord(w)) return;
        // `#note{` opens a struct
        if (std.mem.eql(u8, w, "#sorted-map{")) return self.openBrace(.sorted_map);
        if (std.mem.eql(u8, w, "#sorted-set{")) return self.openBrace(.sorted_set);
        // `#u8[` opens an array, `*u8[` a buffer
        if (w.len > 2 and (w[0] == '#' or w[0] == '*') and w[w.len - 1] == '[') {
            const elem = arrays.elementKind(w[1 .. w.len - 1]) orelse return error.UnknownWord;
            return self.openBrace(if (w[0] == '#') .{ .array = elem } else .{ .buffer = elem });
        }
        if (w.len > 2 and w[0] == '#' and w[w.len - 1] == '{') {
            const t = self.structs.get(w[1 .. w.len - 1]) orelse return error.UnknownWord;
            if (t.is_union) return error.TypeMismatch;
            const open = try self.a.create(OpenRecord);
            open.* = .{ .type = t };
            try self.openBrace(.{ .record = open });
            if (self.builders.getLastOrNull()) |b| open.at = b.ops.items.len;
            return;
        }
        const found = self.lookup(w);
        if (found) |word| {
            if (word.impl == .immediate) {
                if (coverage.enabled) word.hits.* += 1;
                // these write files, start an editor or print
                if (self.dry) inline for (.{ "see", "edit", "save", "help", "apropos" }) |quiet| {
                    if (std.mem.eql(u8, word.name, quiet)) {
                        _ = try self.lex.?.next(self.a);
                        return;
                    }
                };
                return word.impl.immediate(self);
            }
            if (word.imm) {
                // a program's own word that runs while compiling is not run when only reading
                if (self.dry and word.seq != 0) return;
                return self.run(&.{.{ .call = word }});
            }
        }

        // ---- locals ----
        if (try self.reachLocal(self.builders.items.len, w)) |idx| return self.emit(.{ .local_get = idx });
        if (found) |word| return self.emit(.{ .call = word });
        if (w.len > 1 and w[0] == '\'' and w[1] != '(' and w[1] != '[') return self.tick(w[1..]);
        if (std.fmt.parseInt(i64, w, 10)) |n| return self.emit(.{ .push = .{ .int = n } }) else |_| {}
        if (rational.decimal(w)) |x| return self.emit(.{ .push = .{ .float = x } });
        if (rational.parse(w)) |f| {
            return self.emit(.{ .push = .{ .rat = try rational.make(f.n, f.d) } });
        }
        if (w.len > 1 and w[0] == ':') return self.emit(.{ .push = .{ .kw = try self.intern(w[1..]) } });
        if (w.len > 6 and std.mem.startsWith(u8, w, "error.")) return self.emit(.{ .push = .{ .@"error" = try self.intern(w[6..]) } });
        // An unknown token that starts or ends with a one-character immediate
        // word of a vocabulary  is
        // that word next to the rest, as if written with a space.
        if (w.len > 1) {
            if (self.lookup(w[0..1])) |p| if (p.imm) {
                const at = if (self.lex) |lx| lx.pos else 0;
                try self.feedWord(w[0..1]);
                // the word has taken the text, the rest with it
                if (self.lex) |lx| if (lx.pos != at) return;
                return self.feedWord(w[1..]);
            };
            if (self.lookup(w[w.len - 1 ..])) |p| if (p.imm) {
                try self.feedWord(w[0 .. w.len - 1]);
                return self.feedWord(w[w.len - 1 ..]);
            };
        }
        self.err_token = w;
        return error.UnknownWord;
    }

    /// Directly in a struct literal, `field:` says which field the value after it is.
    fn fieldWord(self: *Vm, w: []const u8) Error!bool {
        if (w.len < 2 or w[w.len - 1] != ':') return false;
        const floor = if (self.builders.getLastOrNull()) |body| body.braces else 0;
        if (self.braces.items.len <= floor) return false;
        const open = switch (self.braces.getLast()) {
            .record => |r| r,
            else => return false,
        };
        const t = open.type;
        const field = for (t.fields, 0..) |f, i| {
            if (std.mem.eql(u8, f, w[0 .. w.len - 1])) break i;
        } else {
            if (self.lookup(w) != null) return false;
            self.err_token = try std.fmt.allocPrint(self.a, "{s} has no field {s}", .{ t.name, w[0 .. w.len - 1] });
            return error.Syntax;
        };
        if (open.named.items.len == 0) {
            // nothing may stand before the first name
            const given = if (self.builders.getLastOrNull()) |b|
                b.ops.items.len != open.at
            else
                !self.dry and self.stack.items.len != self.marks.getLast();
            if (given) {
                self.err_token = "a struct literal is all named fields or none";
                return error.Syntax;
            }
        } else try self.emit(.{ .call = self.kernel.words.get("mark>one").? });
        for (open.named.items) |i| if (i == field) {
            self.err_token = try std.fmt.allocPrint(self.a, "{s} is given twice", .{w});
            return error.Syntax;
        };
        try open.named.append(self.a, @intCast(field));
        try self.emit(.{ .call = self.kernel.words.get("mark").? });
        return true;
    }

    /// The value after `=` in a `struct`: one word or bracketed literal, run now.
    pub fn readDefault(self: *Vm) Error!Value {
        const builders = self.builders.items.len;
        const braces = self.braces.items.len;
        errdefer {
            self.builders.shrinkRetainingCapacity(builders);
            self.braces.shrinkRetainingCapacity(braces);
        }
        try self.beginBody(.quote);
        while (true) {
            const tok = (try self.lex.?.next(self.a)) orelse return error.Syntax;
            if (tok == .word and std.mem.eql(u8, tok.word, ";") and self.braces.items.len == braces) return error.Syntax;
            try self.feed(tok);
            if (self.builders.items.len == builders + 1 and self.braces.items.len == braces and self.data.open.items.len == 0) break;
        }
        const code = try self.finishBody();
        // only read, so nothing of it runs
        if (self.dry) return .nil;
        const height = self.stack.items.len;
        try self.run(code.ops);
        if (self.stack.items.len != height + 1) {
            self.err_token = "struct: a default is one value";
            return error.Syntax;
        }
        return self.pop();
    }

    /// `'name`: a quotation that calls that one word, as `'( name )` is.
    fn tick(self: *Vm, name: []const u8) Error!void {
        // where a local has the name, the word is not what it means here
        if (self.currentScope().find(name) != null or self.isOuterLocal(name)) {
            self.err_token = try std.fmt.allocPrint(self.a, "'{s}: {s} is a local; ' takes a word", .{ name, name });
            return error.Syntax;
        }
        const word = self.lookup(name) orelse {
            self.err_token = name;
            return error.UnknownWord;
        };
        if (word.impl == .immediate or word.imm) {
            self.err_token = try std.fmt.allocPrint(self.a, "'{s}: {s} runs while the line is read and cannot be handed on", .{ name, name });
            return error.Syntax;
        }
        const code = try self.a.create(Code);
        code.* = .{
            .ops = try self.a.dupe(Op, &.{.{ .call = word }}),
            .lines = try self.a.dupe(u32, &.{self.line()}),
            .file = self.file,
            .nslots = 0,
            .name = if (self.def_word) |d| d.name else "",
            .quote = true,
        };
        const cl = try self.a.create(Closure);
        cl.* = .{ .code = code, .curried = &.{} };
        try self.emit(.{ .push = .{ .quot = cl } });
    }

    pub fn openBrace(self: *Vm, b: Brace) Error!void {
        try self.braces.append(self.a, b);
        try self.emit(.{ .call = self.kernel.words.get("mark").? });
    }

    /// `try` stands in a definition's own body, so that leaving it leaves the word.
    pub fn compileTry(self: *Vm) Error!void {
        const body = self.builders.getLastOrNull();
        if (body == null or body.?.kind != .def or self.braces.items.len != body.?.braces) {
            self.err_token = "try goes directly in a definition, not in '( ) or [ ]";
            return error.Syntax;
        }
        try self.emit(.@"try");
    }

    /// Is a list the innermost thing open? Then `)` closes it, and not a quotation.
    pub fn inList(self: *Vm) bool {
        const floor = if (self.builders.getLastOrNull()) |body| body.braces else 0;
        return self.braces.items.len > floor and self.braces.getLast() == .list;
    }

    /// `]` closes a vector or array, `)` a list, `}` a map, a set or a struct
    pub fn closeBrace(self: *Vm, comptime closer: u8) Error!void {
        // a body cannot close a bracket opened outside it
        const floor = if (self.builders.getLastOrNull()) |body| body.braces else 0;
        if (self.braces.items.len <= floor) return error.Syntax;
        const b = self.braces.pop().?;
        const closes: u8 = switch (b) {
            .vec, .array, .buffer => ']',
            .list => ')',
            .map, .set, .sorted_map, .sorted_set, .record => '}',
        };
        if (closes != closer) return error.Syntax;
        const name = switch (b) {
            .vec => "mark>vec",
            .map => "mark>map",
            .set => "mark>set",
            .list => "mark>list",
            .sorted_map => "mark>sorted-map",
            .sorted_set => "mark>sorted-set",
            inline .array, .buffer => |elem, tag| name: {
                try self.emit(.{ .push = .{ .kw = try self.intern(@tagName(elem)) } });
                break :name "mark>" ++ @tagName(tag);
            },
            .record => |open| name: {
                const t = open.type;
                if (open.named.items.len > 0) {
                    try self.emit(.{ .call = self.kernel.words.get("mark>one").? });
                    for (t.defaults, 0..) |d, i| {
                        if (d != null or std.mem.indexOfScalar(u32, open.named.items, @intCast(i)) != null) continue;
                        self.err_token = try std.fmt.allocPrint(self.a, "{s}: the field {s} has no default and is not given", .{ t.name, t.fields[i] });
                        return error.Syntax;
                    }
                }
                // the declaration goes into the code, so declaring the name again
                // leaves what is already compiled alone. Its values say which field
                // each one written is.
                const order = try self.a.alloc(Value, open.named.items.len);
                for (order, open.named.items) |*x, i| x.* = .{ .int = i };
                const of = try self.a.create(records.Record);
                of.* = .{ .type = t, .values = order };
                try self.emit(.{ .push = .{ .record = of } });
                break :name "mark>struct";
            },
        };
        try self.emit(.{ .call = self.kernel.words.get(name).? });
    }

    /// The one pointer for keyword `name`.
    pub fn intern(self: *Vm, name: []const u8) Allocator.Error![]const u8 {
        if (self.keywords.getKey(name)) |k| return k;
        const k = try self.a.dupe(u8, name);
        try self.keywords.put(self.a, k, {});
        return k;
    }

    fn beginBody(self: *Vm, kind: @FieldType(Builder, "kind")) Error!void {
        const scope = try self.a.create(Scope);
        scope.* = .{};
        try self.builders.append(self.a, .{ .kind = kind, .scope = scope, .braces = self.braces.items.len });
    }

    fn finishBody(self: *Vm) Error!*const Code {
        var b = self.builders.pop().?;
        // a bracket opened in a body is closed in it
        if (self.braces.items.len != b.braces) return error.Syntax;
        if (b.blocks.getLastOrNull()) |open| return self.badBlock(if (open.given) |g| g.form() else "a block without its `end`");
        // a jump onto a jump goes straight on, so a call before it is seen to be the last
        var i = b.ops.items.len;
        while (i > 0) {
            i -= 1;
            if (b.ops.items[i] != .jump) continue;
            const to = i + 1 + b.ops.items[i].jump;
            if (to < b.ops.items.len and b.ops.items[to] == .jump) b.ops.items[i].jump += 1 + b.ops.items[to].jump;
        }
        const code = try self.a.create(Code);
        code.* = .{
            .ops = try b.ops.toOwnedSlice(self.a),
            .lines = try b.lines.toOwnedSlice(self.a),
            .file = self.file,
            .nslots = @intCast(b.scope.names.items.len),
            .name = if (self.def_word) |w| w.name else "",
            .quote = b.kind == .quote,
        };
        return code;
    }

    /// `'( a b => ... )` is `'( to b to a ... )`: the names before `=>` take the
    /// inputs, last name from the top of the stack. Without a `=>` before the
    /// first non-word token the tokens are left alone.
    pub fn openQuote(self: *Vm) Error!void {
        try self.beginBody(.quote);
        _ = try self.quoteHeader();
    }

    /// The slot of local `name` in the body `level` deep (0 is the top), if it has one.
    /// A quotation that reads a local from around it gets a slot of its own for it.
    fn reachLocal(self: *Vm, level: usize, name: []const u8) Allocator.Error!?u32 {
        const scope = if (level == 0) self.top else self.builders.items[level - 1].scope;
        if (scope.find(name)) |i| return i;
        const body = if (level == 0) null else &self.builders.items[level - 1];
        if (body == null or body.?.kind == .def or (body.?.kind == .block and body.?.scope != self.top)) return null;
        const from = try self.reachLocal(level - 1, name) orelse return null;
        const to = try scope.declare(self.a, name);
        try self.builders.items[level - 1].captures.append(self.a, .{ .from = from, .to = to });
        return to;
    }

    /// Is `name` a local of a body around the open quotation, which it can only read?
    fn isOuterLocal(self: *const Vm, name: []const u8) bool {
        var i = self.builders.items.len;
        if (i == 0 or self.builders.items[i - 1].kind == .def) return false;
        i -= 1;
        while (i > 0) {
            i -= 1;
            const b = self.builders.items[i];
            if (b.scope.find(name) != null) return true;
            if (b.kind == .def) return false;
        }
        return self.top.find(name) != null;
    }

    /// A local may take a built-in word's name, but the word is then out of reach, and code
    /// that means it gets the value without a mistake to show for it.
    fn warnIfHides(self: *Vm, name: []const u8, offset: usize) Error!void {
        // the prelude is the built-ins' own
        if (self.lex.?.static) return;
        const word = self.kernel.words.get(name) orelse return;
        if (word.seq != 0) return;
        try self.warn(offset, try std.fmt.allocPrint(self.a, "the local `{s}` hides the built-in word `{s}`", .{ name, name }));
    }

    /// Refuse a number, a keyword or an error as a name: written in a program it would no
    /// longer mean itself.
    pub fn checkName(self: *Vm, name: []const u8) Error!void {
        const value = std.fmt.parseInt(i64, name, 10) != error.InvalidCharacter or
            rational.decimal(name) != null or rational.parse(name) != null or
            (name.len > 1 and (name[0] == ':' or name[0] == '\'')) or (name.len > 6 and std.mem.startsWith(u8, name, "error."));
        if (!value) return;
        self.err_token = try std.fmt.allocPrint(self.a, "{s} is a value and cannot be a name", .{name});
        return error.Syntax;
    }

    /// Say when a definition takes a built-in word's name.
    pub fn warnIfReplaces(self: *Vm, name: []const u8, offset: usize) Error!void {
        const lx = self.lex orelse return;
        if (lx.static) return;
        if (self.current.words.get(name)) |w| if (w.zig) {
            try self.warn(offset, try std.fmt.allocPrint(self.a, "`{s}` replaces the Zig word of that name", .{name}));
            w.zig = false;
        };
        const word = self.kernel.words.get(name) orelse return;
        if (word.seq != 0) return;
        const does = if (self.current == self.kernel) "replaces" else "hides";
        try self.warn(offset, try std.fmt.allocPrint(self.a, "`{s}` {s} the built-in word `{s}`", .{ name, does, name }));
    }

    /// `to name`: set the local from the stack, declaring it the first time.
    pub fn declareLocal(self: *Vm) Error!void {
        const name = try self.nextWordToken();
        // the names at the top belong to the prompt and the file it started with
        const outside = self.builders.items.len == 0 or self.builders.items[self.builders.items.len - 1].kind == .block;
        if (self.loading != 0 and outside) {
            self.err_token = "to at the top of a loaded file";
            return error.Syntax;
        }
        const own = self.currentScope().find(name);
        const borrowed = if (own) |i| borrowed: {
            const body = self.builders.getLastOrNull() orelse break :borrowed false;
            for (body.captures.items) |c| if (c.to == i) break :borrowed true;
            break :borrowed false;
        } else self.isOuterLocal(name);
        if (borrowed) {
            self.err_token = "to: a quotation cannot change a local from outside; use a box";
            return error.Syntax;
        }
        try self.bindLocal(name, self.lex.?.tok_start);
    }

    /// Set the local `name` of this body from the stack: `to`, and the names a `match` arm
    /// or a `for` gives.
    fn bindLocal(self: *Vm, name: []const u8, offset: usize) Error!void {
        try self.checkName(name);
        const scope = self.currentScope();
        const own = scope.find(name);
        if (own == null) try self.warnIfHides(name, offset);
        const idx = try scope.declare(self.a, name);
        try self.growTop(scope);
        return self.emit(.{ .local_set = idx });
    }

    /// Words that end the search for the `=>` after a quotation's names: the quotation ends
    /// or nests, a comment starts, or a block does, whose `=>` is its own.
    fn isHeaderStop(w: []const u8) bool {
        for ([_][]const u8{ "(", "\\", ")", "'(", "'[", "if", "cond", "match", "while", "for", "+for", "loop", ";", ":" }) |stop| if (std.mem.eql(u8, w, stop)) return true;
        return false;
    }

    fn quoteHeader(self: *Vm) Error!bool {
        const lx = self.lex.?;
        const start = lx.pos;
        var names: std.ArrayList([]const u8) = .empty;
        var offsets: std.ArrayList(usize) = .empty;
        const found = while (try lx.next(self.a)) |t| {
            switch (t) {
                .word => |w| {
                    if (std.mem.eql(u8, w, "=>")) break true;
                    if (std.mem.eql(u8, w, "|")) return self.badBlock("a quotation names its inputs before `=>`: '( x => ... )");
                    if (isHeaderStop(w)) break false;
                    try names.append(self.a, w);
                    try offsets.append(self.a, lx.tok_start);
                },
                else => break false,
            }
        } else false;
        if (!found) {
            lx.pos = start;
            return false;
        }
        const scope = self.currentScope();
        var slots: std.ArrayList(u32) = .empty;
        for (names.items, offsets.items) |n, offset| {
            errdefer lx.tok_start = offset;
            try self.checkName(n);
            // code with a `=>` after it would otherwise be taken for names
            for (n) |c| {
                if (std.ascii.isAlphabetic(c) or c == '_' or c >= 0x80) break;
            } else {
                self.err_token = try std.fmt.allocPrint(self.a, "{s} before => is no name for a local", .{n});
                return error.Syntax;
            }
            try self.warnIfHides(n, offset);
            try slots.append(self.a, try scope.declare(self.a, n));
        }
        var i = slots.items.len;
        while (i > 0) {
            i -= 1;
            try self.emit(.{ .local_set = slots.items[i] });
        }
        return true;
    }

    pub fn endQuote(self: *Vm) Error!void {
        const n = self.builders.items.len;
        if (n == 0 or self.builders.items[n - 1].kind != .quote) return error.Syntax;
        const body = &self.builders.items[n - 1];
        const captures = body.captures.items;
        // what it reads from outside is handed to it as `curry` would: taken first
        for (captures) |c| {
            try body.ops.insert(self.a, 0, .{ .local_set = c.to });
            try body.lines.insert(self.a, 0, if (body.lines.items.len > 0) body.lines.items[0] else self.line());
        }
        const code = try self.finishBody();
        try self.checkBrackets("'( )", code);
        // the code is a constant; the values are those of the moment it is made
        const cl = try self.a.create(Closure);
        cl.* = .{ .code = code, .curried = &.{} };
        for (captures) |c| try self.emit(.{ .local_get = c.from });
        try self.emit(.{ .push = .{ .quot = cl } });
        for (captures) |_| try self.emit(.{ .call = self.kernel.words.get("curry").? });
    }

    /// `: name ... ;`   or   `:: name ( a b -- c ) ... ;`
    pub fn startDef(self: *Vm) Error!void {
        if (self.builders.items.len != 0) return error.Syntax;
        const at = self.lex.?.tok_start;
        const name = try self.nextWordToken();
        try self.checkName(name);
        try self.warnIfReplaces(name, self.lex.?.tok_start);
        const new = !self.current.words.contains(name);
        const word = try self.getOrCreateWord(name);
        const doc = help.region(self.lex.?.src, at);
        // the comments above come along, but not code before the `:` on its line
        const src = self.lex.?.src;
        const line_at = if (std.mem.lastIndexOfScalar(u8, src[0..at], '\n')) |i| i + 1 else 0;
        self.def_from = if (std.mem.trim(u8, src[line_at..at], " \t").len == 0) @intFromPtr(doc.ptr) - @intFromPtr(src.ptr) else at;
        self.def_text.clearRetainingCapacity();
        const old_doc = word.doc;
        const old_imm = word.imm;
        word.doc = if (self.lex.?.static) doc else try self.a.dupe(u8, doc);
        try self.beginBody(.def);
        word.imm = false;
        self.def_word = word;
        self.def_old = .{ .doc = old_doc, .imm = old_imm, .new = new, .vocab = self.current };
        self.def_effect = self.declared();
        self.def_sig = null;
        if (self.def_effect) |d| switch (try signature.parse(self.a, &self.structs, d.text)) {
            .sig => |s| {
                const kept = try self.a.create(signature.Sig);
                kept.* = s;
                self.def_sig = kept;
            },
            .comment => |c| if (c.meant and c.word.len > 0)
                try self.warn(d.offset, try std.fmt.allocPrint(self.a, "`{s}` is no type{s}, so {s} is only a comment", .{ c.word, if (std.mem.eql(u8, c.word, "ratio")) " (say r32, r64 or r128)" else "", d.text })),
        };
        try self.defHeader();
    }

    const Declared = struct { offset: usize, text: []const u8, in: usize, out: usize };

    /// The `( a -- b )` that starts a definition, read without taking it. None when there is
    /// no `--`, or `...` leaves the count open. A `"name"` is read from the source, not taken
    /// from the stack.
    fn declared(self: *Vm) ?Declared {
        const src = self.lex.?.src;
        var i = self.lex.?.pos;
        while (true) {
            while (i < src.len and std.ascii.isWhitespace(src[i])) i += 1;
            if (i >= src.len or src[i] != '\\') break;
            i = std.mem.indexOfScalarPos(u8, src, i, '\n') orelse src.len;
        }
        if (i + 1 >= src.len or src[i] != '(' or !Lexer.isComment(src, i + 1)) return null;
        const end = Lexer.commentEnd(src, i + 1) orelse return null;
        var d: Declared = .{ .offset = i, .text = src[i .. end + 1], .in = 0, .out = 0 };
        var after = false;
        var words = std.mem.tokenizeAny(u8, src[i + 1 .. end], " \t\r\n");
        while (words.next()) |w| {
            if (std.mem.eql(u8, w, "--")) {
                after = true;
            } else if (std.mem.indexOf(u8, w, "..") != null) {
                return null;
            } else if (w[0] != '"') {
                if (after) d.out += 1 else d.in += 1;
            }
        }
        return if (after) d else null;
    }

    /// `: name ( a b -- c ) a b => ...`: names before `=>` take the inputs, as in a
    /// quotation. The stack comment is only a comment.
    fn defHeader(self: *Vm) Error!void {
        const lx = self.lex.?;
        const before = lx.pos;
        const tok_start = lx.tok_start;
        while (true) {
            const at = lx.pos;
            const t = (try lx.next(self.a)) orelse break;
            if (t == .word and std.mem.eql(u8, t.word, "(") and Lexer.isComment(lx.src, lx.pos)) {
                lx.skipComment();
            } else if (t == .word and std.mem.eql(u8, t.word, "\\")) {
                lx.skipLine();
            } else {
                lx.pos = at;
                break;
            }
        }
        if (try self.quoteHeader()) return;
        // no names: the comments are read again as the comments they are
        lx.pos = before;
        lx.tok_start = tok_start;
    }

    pub fn endDef(self: *Vm) Error!void {
        if (self.builders.items.len != 1 or self.builders.items[0].kind != .def)
            return error.Syntax;
        const code = try self.finishBody();
        const word = self.def_word.?;
        self.def_word = null;
        const old = word.impl;
        const old_sig = word.sig;
        word.impl = .{ .code = code };
        word.sig = self.def_sig;
        errdefer {
            word.impl = old;
            word.sig = old_sig;
            self.restoreDef(word);
        }
        try self.checkTypes(word);
        word.pure = false;
        const lx = self.lex.?;
        try self.def_text.appendSlice(self.a, lx.src[@min(self.def_from, lx.pos)..lx.pos]);
        self.noteDefined(word, try self.a.dupe(u8, self.def_text.items));
        self.said = lx.pos;
        self.last_def = word;
    }

    fn restoreDef(self: *Vm, word: *Word) void {
        word.doc = self.def_old.doc;
        word.imm = self.def_old.imm;
        // a new word that is refused leaves no name behind
        if (self.def_old.new) _ = self.def_old.vocab.words.remove(word.name);
    }

    /// Could `w` take more than `room` values? Where what it takes is not written down,
    /// only with few there: what still reaches too far is seen when it runs.
    fn mayTakeBelow(self: *Vm, w: *const Word, room: usize) bool {
        if (types.arity(self, w)) |n| return n.in > room;
        return room < 10;
    }

    /// Refuse code outside a definition, or a quotation, in which a word between brackets
    /// takes what stands before them (types.zig). `name` is what the error calls it.
    fn checkBrackets(self: *Vm, name: []const u8, code: *const Code) Error!void {
        // a quotation runs somewhere else, so what is open here is not around it
        const mark = if (code.quote) null else self.marks.getLastOrNull();
        // more than any word takes is as good as all of them
        const room: ?usize = if (mark) |m| @min(self.stack.items.len -| m, 64) else null;
        if (room == null) for (code.ops) |op| {
            if (op == .call and std.mem.eql(u8, op.call.name, "mark")) break;
        } else return;
        if (types.countsRight(self, code, room)) return;
        // most of it is small: no pages asked for each word
        var small = std.heap.stackFallback(16 << 10, std.heap.page_allocator);
        var arena: std.heap.ArenaAllocator = .init(small.get());
        defer arena.deinit();
        const why = try types.takesBelow(self, arena.allocator(), code, room) orelse return;
        self.err_token = name;
        self.type_note = try self.a.dupe(u8, why);
        return error.TypeMismatch;
    }

    /// Refuse a definition that can never work (types.zig).
    fn checkTypes(self: *Vm, word: *Word) Error!void {
        var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer arena.deinit();
        switch (try types.infer(self, arena.allocator(), word)) {
            .clash => |why| {
                self.err_token = word.name;
                self.type_note = try self.a.dupe(u8, why);
                return error.TypeMismatch;
            },
            .effect => |e| if (self.def_effect) |d| {
                // what only passes through is not seen, so the comment may take more
                const net = @as(isize, @intCast(d.out)) - @as(isize, @intCast(d.in));
                const real = @as(isize, @intCast(e.out.len)) - @as(isize, @intCast(e.in.len));
                if (net != real or d.in < e.in.len) {
                    var said: Io.Writer.Allocating = .init(self.a);
                    e.write(&said.writer) catch return error.OutOfMemory;
                    try self.warn(d.offset, try std.fmt.allocPrint(self.a, "`{s}` says {s} but the code does {s}", .{ word.name, d.text, said.written() }));
                }
            },
            .declared, .diverges => {},
            // what cannot be followed is refused; `any` in the signature lets it through
            .unknown => |why| {
                if (self.def_sig) |s| if (types.hasAny(s)) return;
                self.err_token = word.name;
                self.type_note = try std.fmt.allocPrint(self.a, "cannot be checked: {s}; give it a signature, or one with `any`", .{why});
                return error.TypeMismatch;
            },
        }
    }
};

// ---------------------------------------------------------------- output --

pub fn writeValue(w: *Io.Writer, v: Value, repr: bool) Io.Writer.Error!void {
    return writeValueDepth(w, v, repr, 0);
}

pub fn writeValueDepth(w: *Io.Writer, v: Value, repr: bool, depth: u8) Io.Writer.Error!void {
    if (depth > 6) return w.writeAll("...");
    switch (v) {
        .int => |i| try w.print("{d}", .{i}),
        .rat => |r| try w.print("{d}/{d}", .{ r.num, r.den }),
        .float => |f| {
            try w.print("{d}", .{f});
            // a decimal stays one, also when it is whole
            if (std.math.isFinite(f) and @floor(f) == f) try w.writeAll(".0");
        },
        .boolean => |b| try w.writeAll(if (b) "true" else "false"),
        .str => |s| if (repr) try w.print("\"{s}\"", .{s}) else try w.writeAll(s),
        .quot => try w.writeAll("'(...)"),
        // as it is written: the value, then the variant's word
        .record => |r| if (r.type.is_union) {
            for (r.values) |x| {
                try writeValueDepth(w, x, true, depth + 1);
                try w.writeByte(' ');
            }
            try w.print("{s}.{s}", .{ r.type.name, r.type.fields[r.tag] });
        } else {
            try w.print("#{s}{{", .{r.type.name});
            for (r.values, 0..) |x, i| {
                if (i != 0) try w.writeByte(' ');
                try writeValueDepth(w, x, true, depth + 1);
            }
            try w.writeByte('}');
        },
        .vec => |x| {
            try w.writeByte('[');
            for (0..x.len) |i| {
                if (i != 0) try w.writeByte(' ');
                try writeValueDepth(w, x.get(i), true, depth + 1);
            }
            try w.writeByte(']');
        },
        .box => |b| {
            try w.writeAll("<box ");
            try writeValueDepth(w, b.*, true, depth + 1);
            try w.writeByte('>');
        },
        .map => |m| {
            try w.writeByte('{');
            var first = true;
            try writeMap(w, m.root, depth, &first);
            try w.writeByte('}');
        },
        .kw => |k| try w.print(":{s}", .{k}),
        inline .array, .buffer => |x, tag| {
            try w.print("{c}{s}[", .{ @as(u8, if (tag == .array) '#' else '*'), @tagName(x.elem) });
            for (0..x.len) |i| {
                if (i != 0) try w.writeByte(' ');
                try writeValueDepth(w, x.get(i), true, depth + 1);
            }
            try w.writeByte(']');
        },
        .set => |s| {
            try w.writeAll("#{");
            var first = true;
            try writeSet(w, s.root, depth, &first);
            try w.writeByte('}');
        },
        .list => |l| {
            try w.writeByte('(');
            for (0..l.len) |i| {
                if (i != 0) try w.writeByte(' ');
                try writeValueDepth(w, l.get(i), true, depth + 1);
            }
            try w.writeByte(')');
        },
        .lazy => |s| try lazies.write(w, s, depth),
        .sorted_map, .sorted_set => |t| {
            try w.writeAll(if (v == .sorted_map) "#sorted-map{" else "#sorted-set{");
            for (0..t.count()) |i| {
                const e = t.nth(i);
                if (i != 0) try w.writeByte(' ');
                try writeValueDepth(w, e.key, true, depth + 1);
                if (v != .sorted_map) continue;
                try w.writeByte(' ');
                try writeValueDepth(w, e.value, true, depth + 1);
            }
            try w.writeByte('}');
        },
        .@"error" => |n| try w.print("error.{s}", .{n}),
        .word => |x| try w.print("<word {s}>", .{x.name}),
        .nil => try w.writeAll("nil"),
        .ok => try w.writeAll("ok"),
    }
}

fn writeSet(w: *Io.Writer, node: anytype, depth: u8, first: *bool) Io.Writer.Error!void {
    const n = node orelse return;
    for (n.entries) |e| {
        if (!first.*) try w.writeByte(' ');
        first.* = false;
        try writeValueDepth(w, e.key, true, depth + 1);
    }
    for (n.kids) |kid| try writeSet(w, @as(@TypeOf(node), kid), depth, first);
}

fn writeMap(w: *Io.Writer, node: anytype, depth: u8, first: *bool) Io.Writer.Error!void {
    const n = node orelse return;
    for (n.entries) |e| {
        if (!first.*) try w.writeByte(' ');
        first.* = false;
        try writeValueDepth(w, e.key, true, depth + 1);
        try w.writeByte(' ');
        try writeValueDepth(w, e.value, true, depth + 1);
    }
    for (n.kids) |kid| try writeMap(w, @as(@TypeOf(node), kid), depth, first);
}

pub fn errorMessage(e: Error) []const u8 {
    return switch (e) {
        error.StackUnderflow => "stack underflow",
        error.StackOverflow => "stack overflow",
        error.TypeMismatch => "type mismatch",
        error.OutOfRange => "out of range",
        error.UnknownWord => "unknown word",
        error.UnknownVocab => "unknown vocabulary",
        error.UndefinedWord => "word declared but not defined",
        error.DivideByZero => "divide by zero",
        error.CallDepth => "call depth exceeded",
        error.Syntax => "syntax error",
        error.UnterminatedString => "unterminated string",
        error.FileFailed => "could not read the file",
        error.Quit => "quit",
        error.Failed => "failed",
        error.TooDeep => "nested too deeply",
        error.OutOfMemory => "out of memory",
        error.WriteFailed => "write failed",
    };
}
