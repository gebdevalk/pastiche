//! Primitive words implemented in Zig. Everything else lives in forth/prelude.pstc.
const std = @import("std");
const Io = std.Io;
const help = @import("help.zig");
const types = @import("types.zig");
const vm_mod = @import("vm.zig");
const edit = @import("edit.zig");
const basics = @import("basics.zig");
const threads = @import("threads.zig");
const sets = @import("sets.zig");
const arrays = @import("arrays.zig");
const collections = @import("collections.zig");
const words_at = @import("words_at.zig");
const sorted = @import("sorted.zig");
const lazy = @import("lazy.zig");
const tasks = @import("tasks.zig");
const Vm = vm_mod.Vm;
const Value = vm_mod.Value;
const Error = vm_mod.Error;
const Closure = vm_mod.Closure;

const Entry = struct { []const u8, vm_mod.Prim };

const table = [_]Entry{
    // stack
    .{ "dup", dup },
    .{ "drop", drop },
    .{ "swap", swap },
    .{ "over", over },
    .{ "pick", pick },
    .{ "depth", depth },
    // arithmetic / logic
    .{ "+", add },
    .{ "-", sub },
    .{ "*", mul },
    .{ "/", div },
    .{ "mod", mod },
    .{ "gcd", gcdP },
    .{ "lcm", lcmP },
    .{ "sort", sortP },
    .{ "sort-by", sortBy },
    .{ "ident?", identP },
    .{ "ratio", ratio },
    .{ "exact", exactP },
    .{ "floor", floorP },
    .{ "numerator", numerator },
    .{ "denominator", denominator },
    .{ "=", eq },
    .{ "<", lt },
    .{ "and", andP },
    .{ "or", orP },
    .{ "not", notP },
    .{ "nil", pushNil },
    .{ "true", pushTrue },
    .{ "false", pushFalse },
    // quotations / control
    .{ "call", call },
    .{ "curry", curry },
    // strings
    .{ "length", length },
    .{ "top-index", topIndex },
    .{ "substr", substr },
    .{ ">str", toStr },
    .{ "str>int", strToInt },
    // output
    .{ ".", dot },
    .{ "print", print },
    .{ "cr", cr },
    .{ "emit", emit },
    .{ ".s", dotS },
    // vectors: they never change
    .{ "mark", markP },
    .{ "mark>vec", markVec },
    .{ "mark>map", markMap },
    .{ "mark>struct", markStruct },
    .{ "mark>one", markOne },
    .{ "field", fieldP },
    .{ "variant", variantP },
    .{ "pop", popLast },
    // vectors and maps
    .{ "assoc", assoc },
    .{ "random", randomP },
    .{ "seed", seedP },
    // boxes
    .{ "<box>", newBox },
    .{ "@", unbox },
    .{ "!", setBox },
    // keywords
    .{ ">kw", toKw },
    .{ "kw>str", kwToStr },
    .{ "str-loose", strLoose },
    .{ "type-of", typeOf },
    .{ "is-type?", isTypeP },
    // maps: they never change
    .{ ">map", toMap },
    .{ "at-or", atOr },
    .{ "keys", keys },
    // defining words
    .{ "define", define },
    .{ "immediate", immediateP },
    .{ "private", privateP },
    .{ "pure", pureP },
    .{ "<private", privateOpenP },
    .{ "private>", privateCloseP },
    .{ "compile-word", compileWord },
    .{ "compile-literal", compileLiteral },
    .{ "peek-name", peekName },
    .{ "fail", failP },
    .{ "parse-name", parseName },
    .{ "words", words },
    .{ "vocabs", vocabsP },
    .{ "bye", bye },
    // files and time
    .{ "read-file", readFile },
    .{ "write-file", writeFile },
    .{ "append-file", appendFile },
    .{ "sleep", sleep },
    .{ "clock-start", clockStart },
    .{ "time", timeP },
    .{ "sleep-until", sleepUntil },
    // tasks
    .{ "spawn", spawnP },
    .{ "yield", yieldP },
    .{ "run-tasks", runTasks },
    // errors are values
    .{ "catch", catchP },
    .{ "ok", okP },
    // text, input, the program
    .{ "split", splitP },
    .{ "join", joinP },
    .{ "trim", trimP },
    .{ "skip", skipP },
    .{ "read-line", readLine },
    .{ "args", argsP },
    .{ "exit", exitP },
    .{ "load", loadP },
};

/// The syntax. These run while compiling, in whatever vocabulary resolves them.
const immediates = [_]Entry{
    .{ "[", openVec },
    .{ "]", closeVec },
    .{ "{", openMap },
    .{ "#{", openSet },
    .{ "}", closeCurly },
    .{ "struct", structP },
    .{ "union", unionP },
    .{ "see", edit.see },
    .{ "tostackspeak", @import("stackspeak.zig").toStackSpeak },
    .{ "edit", edit.edit },
    .{ "save", edit.save },
    .{ "try", tryP },
    .{ "match", matchP },
    .{ "if", ifP },
    .{ "cond", condP },
    .{ "while", whileP },
    .{ "for", forP },
    .{ "loop", loopP },
    .{ "if'", givenIfP },
    .{ "when'", givenWhenP },
    .{ "while'", givenWhileP },
    .{ "+for", stepForP },
    .{ "(", parenP },
    .{ "\\", lineCommentP },
    .{ ":", colonP },
    .{ ";", semicolonP },
    .{ "to", localP },
    .{ "is", isP },
    .{ "buffer", bufferP },
    .{ ">array", toArrayP },
    .{ "'(", openQuoteP },
    .{ "'[", openDataP },
    .{ ")", closeQuoteP },
    .{ "use:", useP },
    .{ "unuse:", unuseP },
    .{ "in:", inP },
    .{ "close:", closeP },
    .{ "refer", referP },
    .{ "postpone", postponeP },
    .{ "type", typeP },
};

fn openVec(vm: *Vm) Error!void {
    try vm.openBrace(.vec);
}
fn closeVec(vm: *Vm) Error!void {
    try vm.closeBrace(']');
}
fn openMap(vm: *Vm) Error!void {
    try vm.openBrace(.map);
}
fn openSet(vm: *Vm) Error!void {
    try vm.openBrace(.set);
}
fn closeCurly(vm: *Vm) Error!void {
    try vm.closeBrace('}');
}
/// the `:Name` after `struct` or `union`, without its colon
fn typeWritten(vm: *Vm) Error![]const u8 {
    const written = try vm.nextWordToken();
    if (!std.ascii.isUpper(written[0])) {
        vm.err_token = "a type of your own has a capital, as in struct Note";
        return error.Syntax;
    }
    for ([_][]const u8{ "Vec", "Map", "Set", "Quot", "Box", "Array", "Buffer", "Stack", "Queue", "List", "SortedMap", "SortedSet", "LazySeq" }) |taken| {
        if (std.mem.eql(u8, taken, written)) return error.Syntax;
    }
    return vm.a.dupe(u8, written);
}
/// `Stack` and `Queue` are other names for `Vec`
fn isVecAlias(name: []const u8) bool {
    return std.mem.eql(u8, name, "Stack") or std.mem.eql(u8, name, "Queue");
}
pub fn kindWritten(name: []const u8) ?vm_mod.records.FieldKind {
    const written = if (isVecAlias(name)) "Vec" else name;
    return for (std.enums.values(vm_mod.records.FieldKind)) |k| {
        if (k != .none and k != .record and std.mem.eql(u8, vm_mod.records.typeName(k), written)) break k;
    } else null;
}
/// `is name`: compiled to a test of the value's type
fn isP(vm: *Vm) Error!void {
    const name = try vm.nextWordToken();
    vm.err_token = name;
    const known = kindWritten(name) != null or vm.structs.contains(name) or
        for ([_][]const u8{ "word", "nil", "ok" }) |other| {
            if (std.mem.eql(u8, other, name)) break true;
        } else false;
    if (!known) return error.UnknownWord;
    try vm.emit(.{ .push = .{ .kw = try vm.intern(name) } });
    try vm.emit(.{ .call = vm.kernel.words.get("is-type?").? });
}
/// `buffer kind` and `>array kind`: the kind is read here, and the word made to run
fn kindThen(vm: *Vm, word: []const u8) Error!void {
    const name = try vm.nextWordToken();
    vm.err_token = name;
    if (arrays.elementKind(name) == null) return error.UnknownWord;
    try vm.emit(.{ .push = .{ .kw = try vm.intern(name) } });
    try vm.emit(.{ .call = vm.kernel.words.get(word).? });
}
fn bufferP(vm: *Vm) Error!void {
    try kindThen(vm, "new-buffer");
}
fn toArrayP(vm: *Vm) Error!void {
    try kindThen(vm, "to-array");
}
/// ( x kw -- ? )  what `is name` runs
fn isTypeP(vm: *Vm) Error!void {
    const name = switch (try vm.pop()) {
        .kw => |k| k,
        else => return error.TypeMismatch,
    };
    const v = try vm.pop();
    try vm.push(.{ .boolean = if (kindWritten(name)) |k| k.admits(v) else std.mem.eql(u8, name, typeOfName(v)) });
}
/// one letter more, fewer or different, or two changed places
fn oneOff(a: []const u8, b: []const u8) bool {
    if (a.len > b.len) return oneOff(b, a);
    if (b.len - a.len > 1) return false;
    var i: usize = 0;
    while (i < a.len and a[i] == b[i]) i += 1;
    if (a.len != b.len) return std.mem.eql(u8, a[i..], b[i + 1 ..]);
    if (i == a.len) return true;
    if (std.mem.eql(u8, a[i + 1 ..], b[i + 1 ..])) return true;
    return i + 1 < a.len and a[i] == b[i + 1] and a[i + 1] == b[i] and std.mem.eql(u8, a[i + 2 ..], b[i + 2 ..]);
}
/// The kind or type a word was probably meant to be, if it looks like one.
fn kindLike(vm: *Vm, word: []const u8) ?[]const u8 {
    var buf: [64]u8 = undefined;
    var other: [64]u8 = undefined;
    if (word.len == 0 or word.len > buf.len) return null;
    // a number's size that there is none of: i46, u9, f16
    if (word.len > 1 and std.mem.indexOfScalar(u8, "iuf", word[0]) != null) {
        for (word[1..]) |c| {
            if (!std.ascii.isDigit(c)) break;
        } else return "a number's size, as in i64, u8 or f32";
    }
    // what the two sizes of ratio were called
    if (std.mem.eql(u8, word, "ratio")) return "r32, r64 or r128";
    const low = std.ascii.lowerString(&buf, word);
    for (std.enums.values(vm_mod.records.FieldKind)) |k| {
        if (k == .none or k == .record) continue;
        const name = vm_mod.records.typeName(k);
        const l = std.ascii.lowerString(&other, name);
        // in two letters anything is one off
        if (std.mem.eql(u8, low, l) or (l.len > 2 and low.len > 2 and oneOff(low, l))) return name;
    }
    var declared = vm.structs.keyIterator();
    while (declared.next()) |name| {
        if (name.len > other.len) continue;
        const l = std.ascii.lowerString(&other, name.*);
        if (std.mem.eql(u8, low, l) or (l.len > 2 and low.len > 2 and oneOff(low, l))) return name.*;
    }
    return null;
}
/// `union Name  variant kind  bare ... ;`: declare a tagged union, and the word
/// `Name.variant` that makes each one
fn unionP(vm: *Vm) Error!void {
    const records = vm_mod.records;
    if (vm.builders.items.len != 0) return error.Syntax;
    const from = vm.lex.?.tok_start;
    const name = try typeWritten(vm);
    var fields: std.ArrayList([]const u8) = .empty;
    var kinds: std.ArrayList(records.FieldKind) = .empty;
    var of_types: std.ArrayList(?*const records.Type) = .empty;
    var word = try vm.nextWordToken();
    // the variant before took no kind, so this word stands where its kind would
    var bare: ?[]const u8 = null;
    while (!std.mem.eql(u8, word, ";")) {
        vm.err_token = word;
        const here = word;
        const offset = vm.lex.?.tok_start;
        // a kind here would be read as the last variant's
        if (word[0] == ':' or kindWritten(word) != null) return error.Syntax;
        // capitals are for types: one here is a type that is not there
        if (std.ascii.isUpper(word[0])) return error.UnknownWord;
        const variant = try vm.intern(word);
        for (fields.items) |f| if (f.ptr == variant.ptr) return error.Syntax;
        try fields.append(vm.a, variant);
        word = try vm.nextWordToken();
        if (kindWritten(word)) |kind| {
            try kinds.append(vm.a, kind);
            try of_types.append(vm.a, null);
            word = try vm.nextWordToken();
        } else if (vm.structs.contains(word) or std.mem.eql(u8, word, name)) {
            // a union may hold its own type: that is how trees are made (null: itself)
            try kinds.append(vm.a, .record);
            try of_types.append(vm.a, if (std.mem.eql(u8, word, name)) null else vm.structs.get(word).?);
            word = try vm.nextWordToken();
        } else {
            try kinds.append(vm.a, .none);
            try of_types.append(vm.a, null);
        }
        const takes_none = kinds.items[kinds.items.len - 1] == .none;
        if (takes_none) if (bare) |before| if (kindLike(vm, here)) |meant| {
            try vm.warn(offset, try std.fmt.allocPrint(vm.a, "`{s}` is read as a variant of {s} with no value; was it meant as the kind of `{s}`: {s}?", .{ here, name, before, meant }));
        };
        bare = if (takes_none) here else null;
    }
    if (fields.items.len == 0) return error.Syntax;
    const t = try vm.a.create(records.Type);
    t.* = .{ .name = name, .fields = fields.items, .kinds = kinds.items, .is_union = true, .of = of_types.items };
    for (fields.items, 0..) |f, i| {
        const of = try vm.a.create(records.Record);
        of.* = .{ .type = t, .values = &.{}, .tag = @intCast(i) };
        const ops = try vm.a.dupe(vm_mod.Op, &.{ .{ .push = .{ .record = of } }, .{ .call = vm.kernel.words.get("variant").? } });
        const code = try vm.a.create(vm_mod.Code);
        code.* = .{ .ops = ops, .nslots = 0 };
        (try vm.getOrCreateWord(try std.fmt.allocPrint(vm.a, "{s}.{s}", .{ name, f }))).impl = .{ .code = code };
    }
    try vm.structs.put(vm.a, name, t);
    try vm.noteType(name, vm.lex.?.src[from..vm.lex.?.pos]);
    vm.said = vm.lex.?.pos;
}
/// ( x? of -- union )  `of` says which variant, and whether it takes a value
fn variantP(vm: *Vm) Error!void {
    const of = switch (try vm.pop()) {
        .record => |r| r,
        else => return error.TypeMismatch,
    };
    if (!of.type.is_union) return error.TypeMismatch;
    const kind = of.type.kinds[of.tag];
    if (kind == .none) return vm.push(.{ .record = of });
    const x = try vm.pop();
    try of.type.check(of.tag, x);
    const r = try vm.a.create(vm_mod.records.Record);
    r.* = .{ .type = of.type, .values = try vm.a.dupe(Value, &.{x}), .tag = of.tag };
    try vm.push(.{ .record = r });
}
/// `struct Name  field kind ... ;`: declare a struct, and `.field` for each field
fn structP(vm: *Vm) Error!void {
    const records = vm_mod.records;
    if (vm.builders.items.len != 0) return error.Syntax;
    const from = vm.lex.?.tok_start;
    const name = try typeWritten(vm);
    var fields: std.ArrayList([]const u8) = .empty;
    var kinds: std.ArrayList(records.FieldKind) = .empty;
    var of_types: std.ArrayList(?*const records.Type) = .empty;
    var defaults: std.ArrayList(?Value) = .empty;
    while (true) {
        const word = try vm.nextWordToken();
        if (std.mem.eql(u8, word, ";")) break;
        const field = try vm.intern(word);
        for (fields.items) |f| if (f.ptr == field.ptr) return error.Syntax;
        const kind = try vm.nextWordToken();
        vm.err_token = kind;
        try fields.append(vm.a, field);
        if (kindWritten(kind)) |k| {
            try kinds.append(vm.a, k);
            try of_types.append(vm.a, null);
        } else if (vm.structs.contains(kind)) {
            try kinds.append(vm.a, .record);
            try of_types.append(vm.a, vm.structs.get(kind).?);
        } else return error.UnknownWord;

        const lx = vm.lex.?;
        const pos = lx.pos;
        const next = try lx.next(vm.a);
        if (next != null and next.? == .word and std.mem.eql(u8, next.?.word, "=")) {
            const x = try vm.readDefault();
            const i = kinds.items.len - 1;
            vm.err_token = field;
            if (!vm.dry) {
                try kinds.items[i].check(x);
                if (kinds.items[i] == .record and !of_types.items[i].?.same(x.record.type)) return error.TypeMismatch;
            }
            try defaults.append(vm.a, x);
        } else {
            lx.pos = pos;
            // only `any` can hold nothing
            try defaults.append(vm.a, if (kinds.items[kinds.items.len - 1] == .any) .nil else null);
        }
    }
    // every name is checked before any word is made, so a refused struct leaves none
    const accessors = try vm.a.alloc([]const u8, fields.items.len);
    for (accessors, fields.items) |*accessor, f| {
        accessor.* = try std.fmt.allocPrint(vm.a, ".{s}", .{f});
        if (vm.lookup(accessor.*)) |w| if (w.impl == .prim or w.impl == .immediate) {
            vm.err_token = accessor.*;
            return error.Syntax;
        };
    }
    for (accessors, fields.items) |accessor, f| {
        const ops = try vm.a.dupe(vm_mod.Op, &.{ .{ .push = .{ .kw = f } }, .{ .call = vm.kernel.words.get("field").? } });
        const code = try vm.a.create(vm_mod.Code);
        code.* = .{ .ops = ops, .nslots = 0 };
        (try vm.getOrCreateWord(accessor)).impl = .{ .code = code };
    }
    const t = try vm.a.create(records.Type);
    t.* = .{ .name = name, .fields = fields.items, .kinds = kinds.items, .of = of_types.items, .defaults = defaults.items };
    try vm.structs.put(vm.a, name, t);
    try vm.noteType(name, vm.lex.?.src[from..vm.lex.?.pos]);
    vm.said = vm.lex.?.pos;
}

fn matchP(vm: *Vm) Error!void {
    try vm.openMatch();
}

fn ifP(vm: *Vm) Error!void {
    try vm.openIf();
}
fn condP(vm: *Vm) Error!void {
    try vm.openCond();
}
fn whileP(vm: *Vm) Error!void {
    try vm.openWhile();
}
fn loopP(vm: *Vm) Error!void {
    try vm.openLoop();
}
fn givenIfP(vm: *Vm) Error!void {
    try vm.openGiven(.@"if");
}
fn givenWhenP(vm: *Vm) Error!void {
    try vm.openGiven(.when);
}
fn givenWhileP(vm: *Vm) Error!void {
    try vm.openGiven(.@"while");
}
fn forP(vm: *Vm) Error!void {
    try vm.openFor(false);
}
fn stepForP(vm: *Vm) Error!void {
    try vm.openFor(true);
}

fn tryP(vm: *Vm) Error!void {
    try vm.compileTry();
}

/// `( a -- b )` is a comment, anything without a `--` a list
fn parenP(vm: *Vm) Error!void {
    const lx = vm.lex orelse return error.Syntax;
    if (!@import("lexer.zig").Lexer.isComment(lx.src, lx.pos)) return vm.openBrace(.list);
    lx.skipComment();
}
fn lineCommentP(vm: *Vm) Error!void {
    (vm.lex orelse return error.Syntax).skipLine();
}
fn colonP(vm: *Vm) Error!void {
    try vm.startDef();
}
fn semicolonP(vm: *Vm) Error!void {
    try vm.endDef();
}
fn localP(vm: *Vm) Error!void {
    try vm.declareLocal();
}
fn openQuoteP(vm: *Vm) Error!void {
    try vm.openQuote();
}
fn closeQuoteP(vm: *Vm) Error!void {
    if (vm.inList()) return vm.closeBrace(')');
    try vm.endQuote();
}
fn openDataP(vm: *Vm) Error!void {
    try @import("data.zig").open(vm);
}
fn useP(vm: *Vm) Error!void {
    try vm.useVocab(try vm.nextWordToken());
}
fn unuseP(vm: *Vm) Error!void {
    try vm.unuseVocab(try vm.nextWordToken());
}
fn closeP(vm: *Vm) Error!void {
    try vm.closeVocab(try vm.nextWordToken());
}
fn inP(vm: *Vm) Error!void {
    try vm.inVocab(try vm.nextWordToken());
}

fn referP(vm: *Vm) Error!void {
    const name = try vm.nextWordToken();
    if (!std.mem.eql(u8, try vm.nextWordToken(), "as")) return error.Syntax;
    try vm.referVocab(name, try vm.nextWordToken());
}

/// `type name`: print what inference makes of a word
fn typeP(vm: *Vm) Error!void {
    const name = try vm.nextWordToken();
    const w = vm.lookup(name) orelse {
        vm.err_token = name;
        return error.UnknownWord;
    };
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    switch (try types.infer(vm, arena.allocator(), w)) {
        .effect => |e| {
            try vm.out.print("{s} ", .{name});
            try e.write(vm.out);
            try vm.out.writeByte('\n');
        },
        .unknown => |why| try vm.out.print("{s}: not inferred: {s}\n", .{ name, why }),
        .declared => |sig| try vm.out.print("{s} {s}\n", .{ name, sig.text }),
        .diverges => try vm.out.print("{s}: never comes back\n", .{name}),
        .clash => |why| try vm.out.print("{s}: type mismatch: {s}\n", .{ name, why }),
    }
}

pub fn register(vm: *Vm) !void {
    for (immediates) |e| try vm.defImmediate(e[0], e[1]);
    for (table) |e| try vm.defPrim(e[0], e[1]);
    for (basics.entries) |e| try vm.defPrim(e[0], e[1]);
    for (threads.entries) |e| try vm.defPrim(e[0], e[1]);
    for (sets.words) |e| try vm.defPrim(e[0], e[1]);
    for (arrays.words) |e| try vm.defPrim(e[0], e[1]);
    for (collections.words) |e| try vm.defPrim(e[0], e[1]);
    for (words_at.words) |e| try vm.defPrim(e[0], e[1]);
    for (sorted.words) |e| try vm.defPrim(e[0], e[1]);
    for (lazy.words ++ lazy.own) |e| try vm.defPrim(e[0], e[1]);
    for (lazy.own) |e| vm.kernel.words.get(e[0]).?.private = true;
    const ffi = @import("ffi.zig");
    for (ffi.words) |e| try vm.defPrim(e[0], e[1]);
    for (@import("auto.zig").words) |e| try vm.defPrim(e[0], e[1]);
    for (@import("native.zig").words) |e| try vm.defPrim(e[0], e[1]);
    for (@import("gear.zig").words) |e| try vm.defPrim(e[0], e[1]);
    for (@import("gear.zig").immediates) |e| try vm.defImmediate(e[0], e[1]);
    for (ffi.immediates) |e| try vm.defImmediate(e[0], e[1]);
    for (debug.words) |e| try vm.defPrim(e[0], e[1]);
    for (debug.immediates) |e| try vm.defImmediate(e[0], e[1]);
    try vm.defPrim("gc", gcP);
    try vm.defPrim("mem", memP);
    try @import("math.zig").register(vm);
    try help.register(vm);
}

// ----------------------------------------------------------------- stack --

// The hottest words start on a 64-byte boundary, as the loop that calls them does. Without
// it, how fast they are depends on where unrelated changes happen to leave them.
fn dup(vm: *Vm) align(64) Error!void {
    try vm.push(try vm.peek());
}
fn drop(vm: *Vm) align(64) Error!void {
    _ = try vm.pop();
}
fn swap(vm: *Vm) align(64) Error!void {
    const items = vm.stack.items;
    if (items.len < 2) return error.StackUnderflow;
    std.mem.swap(Value, &items[items.len - 1], &items[items.len - 2]);
}
fn over(vm: *Vm) align(64) Error!void { // a b -- a b a
    const items = vm.stack.items;
    if (items.len < 2) return error.StackUnderflow;
    try vm.push(items[items.len - 2]);
}
fn pick(vm: *Vm) Error!void { // ... n -- ... x   (0 pick == dup)
    const n = try vm.popInt();
    const items = vm.stack.items;
    if (n < 0 or n >= items.len) return error.StackUnderflow;
    try vm.push(items[items.len - 1 - @as(usize, @intCast(n))]);
}
fn depth(vm: *Vm) Error!void {
    try vm.push(.{ .int = @intCast(vm.stack.items.len) });
}

// ------------------------------------------------------ arithmetic/logic --

const rational = vm_mod.rational;
const debug = @import("debug.zig");

/// An int or a fraction as a fraction; anything else is a type error.
pub fn frac(v: Value) Error!rational.Frac {
    return switch (v) {
        .int => |i| .{ .num = i, .den = 1 },
        .rat => |r| .{ .num = r.num, .den = r.den },
        else => error.TypeMismatch,
    };
}
fn ratErr(e: rational.Error) Error {
    return switch (e) {
        error.DivideByZero => error.DivideByZero,
        error.OutOfRange => error.OutOfRange,
    };
}
/// `a op b` on two numbers: ints give an int, and a fraction on either side
/// gives an exact fraction (which stays one, even when whole).
fn arith(vm: *Vm, comptime op: enum { add, sub, mul, div }) Error!void {
    const b = try vm.pop();
    const a = try vm.pop();
    if (a == .int and b == .int) {
        const x = a.int;
        const y = b.int;
        return vm.push(.{ .int = switch (op) {
            .add => std.math.add(i64, x, y) catch return error.OutOfRange,
            .sub => std.math.sub(i64, x, y) catch return error.OutOfRange,
            .mul => std.math.mul(i64, x, y) catch return error.OutOfRange,
            .div => std.math.divTrunc(i64, x, y) catch |e| return switch (e) {
                error.DivisionByZero => error.DivideByZero,
                error.Overflow => error.OutOfRange,
            },
        } });
    }
    if (a == .float or b == .float) {
        const x = vm_mod.number(a) orelse return error.TypeMismatch;
        const y = vm_mod.number(b) orelse return error.TypeMismatch;
        if (op == .div and y == 0) return error.DivideByZero;
        return vm.push(.{ .float = switch (op) {
            .add => x + y,
            .sub => x - y,
            .mul => x * y,
            .div => x / y,
        } });
    }
    const fa = try frac(a);
    const fb = try frac(b);
    const r = (switch (op) {
        .add => rational.add(fa, fb),
        .sub => rational.sub(fa, fb),
        .mul => rational.mul(fa, fb),
        .div => rational.div(fa, fb),
    }) catch |e| return ratErr(e);
    try vm.push(.{ .rat = r });
}
fn add(vm: *Vm) align(64) Error!void {
    return arith(vm, .add);
}
fn sub(vm: *Vm) align(64) Error!void {
    return arith(vm, .sub);
}
fn mul(vm: *Vm) align(64) Error!void {
    return arith(vm, .mul);
}
/// Whole numbers divide truncating (`7 2 /` is 3); with a fraction on either
/// side the quotient is exact (`7 2 ratio 2 /` is 7/4). `ratio` makes 7/2.
fn div(vm: *Vm) align(64) Error!void {
    return arith(vm, .div);
}
fn mod(vm: *Vm) align(64) Error!void {
    const b = try vm.popInt();
    const a = try vm.popInt();
    if (b == 0) return error.DivideByZero;
    // minInt rem -1 overflows in the machine; the remainder is 0
    try vm.push(.{ .int = if (b == -1) 0 else @rem(a, b) });
}
/// ( a b -- g )  greatest common divisor
fn gcdP(vm: *Vm) Error!void {
    const b = try vm.popInt();
    const a = try vm.popInt();
    try vm.push(.{ .int = std.math.cast(i64, rational.gcd(a, b)) orelse return error.OutOfRange });
}
/// ( a b -- l )  least common multiple
fn lcmP(vm: *Vm) Error!void {
    const b = try vm.popInt();
    const a = try vm.popInt();
    try vm.push(.{ .int = rational.lcm(a, b) catch |e| return ratErr(e) });
}
/// ( x -- x' )  a decimal as the fraction it stands for (0.9 is 9/10); anything else as it is
fn exactP(vm: *Vm) Error!void {
    const v = try vm.pop();
    if (v != .float) return vm.push(v);
    const r = rational.closest(v.float, rational.decimal_den) catch |e| return ratErr(e);
    try vm.push(if (r.den == 1) .{ .int = r.num } else .{ .rat = r });
}
/// ( x -- n )  the whole number not above x
fn floorP(vm: *Vm) Error!void {
    const v = try vm.pop();
    try vm.push(.{ .int = switch (v) {
        .int => |i| i,
        .rat => |r| @divFloor(@as(i64, r.num), r.den),
        .float => |f| if (@abs(f) < 0x1p62) @intFromFloat(@floor(f)) else return error.OutOfRange,
        else => return error.TypeMismatch,
    } });
}
/// ( n d -- n/d )  the exact fraction
fn ratio(vm: *Vm) Error!void {
    const d = try vm.popInt();
    const n = try vm.popInt();
    try vm.push(.{ .rat = rational.make(n, d) catch |e| return ratErr(e) });
}
/// ( n -- int )  an int is its own numerator
fn numerator(vm: *Vm) Error!void {
    try vm.push(.{ .int = @intCast((try frac(try vm.pop())).num) });
}
/// ( n -- int )
fn denominator(vm: *Vm) Error!void {
    try vm.push(.{ .int = @intCast((try frac(try vm.pop())).den) });
}

const valuesEqual = vm_mod.valuesEqual;
fn eq(vm: *Vm) align(64) Error!void {
    const b = try vm.pop();
    const a = try vm.pop();
    try vm.push(.{ .boolean = try lazy.same(vm, a, b) });
}
/// The order `<` and `sort` use: numbers by value, strings and keywords
/// alphabetically (two of the same kind only).
fn lessThan(a: Value, b: Value) Error!bool {
    if (a == .int and b == .int) return a.int < b.int;
    if (a == .vec and b == .vec) { // lexicographic, the shorter first when one starts the other
        if (!vm_mod.descend()) return error.TooDeep;
        defer vm_mod.ascend();
        for (0..@min(a.vec.len, b.vec.len)) |i| {
            if (try lessThan(a.vec.get(i), b.vec.get(i))) return true;
            if (try lessThan(b.vec.get(i), a.vec.get(i))) return false;
        }
        return a.vec.len < b.vec.len;
    }
    if (a == .str and b == .str) return std.mem.lessThan(u8, a.str, b.str);
    if (a == .kw and b == .kw) return std.mem.lessThan(u8, a.kw, b.kw);
    if (a == .float or b == .float) {
        const x = vm_mod.number(a) orelse return error.TypeMismatch;
        const y = vm_mod.number(b) orelse return error.TypeMismatch;
        if (b == .float) {
            if (vm_mod.wholeOf(a)) |i| return vm_mod.orderIntFloat(i, y) == .lt;
        }
        if (a == .float) {
            if (vm_mod.wholeOf(b)) |i| return vm_mod.orderIntFloat(i, x) == .gt;
        }
        return x < y;
    }
    return rational.less(try frac(a), try frac(b));
}
/// where `a` stands to `b` in that order
pub fn order(a: Value, b: Value) Error!std.math.Order {
    if (a == .int and b == .int) return std.math.order(a.int, b.int);
    if (try lessThan(a, b)) return .lt;
    return if (try lessThan(b, a)) .gt else .eq;
}
/// ( a b -- ? )
fn lt(vm: *Vm) align(64) Error!void {
    const b = try vm.pop();
    const a = try vm.pop();
    if (a == .int and b == .int) return vm.push(.{ .boolean = a.int < b.int });
    try vm.push(.{ .boolean = try lessThan(a, b) });
}
/// ( vec -- sorted )  in the order of `<`
fn sortP(vm: *Vm) Error!void {
    const items = try itemsOf(vm, try popVec(vm));
    var failed = false;
    std.mem.sort(Value, items, &failed, struct {
        fn less(f: *bool, a: Value, b: Value) bool {
            return lessThan(a, b) catch {
                f.* = true;
                return false;
            };
        }
    }.less);
    if (failed) return error.TypeMismatch;
    try vm.push(try vecValue(vm, try Vec.fromSlice(vm.a, items)));
}
/// ( vec keys -- vec' )  the items in the order of their keys (vectors compare
/// element by element); items with equal keys stay in their order
fn sortBy(vm: *Vm) Error!void {
    const keys_ = try itemsOf(vm, try popVec(vm));
    const items = try itemsOf(vm, try popVec(vm));
    if (keys_.len != items.len) return error.OutOfRange;
    const idx = try vm.a.alloc(usize, items.len);
    defer vm.a.free(idx);
    for (idx, 0..) |*x, i| x.* = i;
    var failed = false;
    const Ctx = struct { keys: []const Value, failed: *bool };
    std.sort.block(usize, idx, Ctx{ .keys = keys_, .failed = &failed }, struct {
        fn less(c: Ctx, a: usize, b: usize) bool {
            return lessThan(c.keys[a], c.keys[b]) catch {
                c.failed.* = true;
                return false;
            };
        }
    }.less);
    if (failed) return error.TypeMismatch;
    const out = try vm.a.alloc(Value, idx.len);
    for (out, idx) |*x, i| x.* = items[i];
    try vm.push(try vecValue(vm, try Vec.fromSlice(vm.a, out)));
}
/// ( str -- ? )  a name: a letter, then letters, digits and _
fn identP(vm: *Vm) Error!void {
    const s = try vm.popStr();
    var ok = s.len > 0 and std.ascii.isAlphabetic(s[0]);
    for (s) |c| ok = ok and (std.ascii.isAlphanumeric(c) or c == '_');
    try vm.push(.{ .boolean = ok });
}
fn andP(vm: *Vm) Error!void {
    const b = try vm.pop();
    const a = try vm.pop();
    if (a == .boolean and b == .boolean) return vm.push(.{ .boolean = a.boolean and b.boolean });
    if (a == .int and b == .int) return vm.push(.{ .int = a.int & b.int });
    return error.TypeMismatch;
}
fn orP(vm: *Vm) Error!void {
    const b = try vm.pop();
    const a = try vm.pop();
    if (a == .boolean and b == .boolean) return vm.push(.{ .boolean = a.boolean or b.boolean });
    if (a == .int and b == .int) return vm.push(.{ .int = a.int | b.int });
    return error.TypeMismatch;
}
fn notP(vm: *Vm) Error!void {
    switch (try vm.pop()) {
        .boolean => |b| try vm.push(.{ .boolean = !b }),
        .int => |i| try vm.push(.{ .int = ~i }),
        else => return error.TypeMismatch,
    }
}
fn pushTrue(vm: *Vm) Error!void {
    try vm.push(.{ .boolean = true });
}
fn pushFalse(vm: *Vm) Error!void {
    try vm.push(.{ .boolean = false });
}

// ------------------------------------------------- quotations / control --

fn call(vm: *Vm) Error!void {
    try vm.callValue(try vm.pop());
}
/// ( x quot -- quot' )   quot' pushes x, then runs quot
fn curry(vm: *Vm) Error!void {
    const q = try vm.popQuot();
    const v = try vm.pop();
    // the closure and what it holds in one block
    const n = q.curried.len + 1;
    const block = try vm.a.alignedAlloc(u8, .of(Closure), @sizeOf(Closure) + n * @sizeOf(Value));
    const curried = @as([*]Value, @ptrCast(@alignCast(block.ptr + @sizeOf(Closure))))[0..n];
    curried[0] = v;
    @memcpy(curried[1..], q.curried);
    const cl: *Closure = @ptrCast(block.ptr);
    cl.* = .{ .code = q.code, .curried = curried };
    try vm.push(.{ .quot = cl });
}

// --------------------------------------------------------------- strings --

/// ( seq -- n )  string, vector, map or set
pub fn length(vm: *Vm) Error!void {
    const n: usize = switch (try vm.pop()) {
        .str => |s| s.len,
        .vec => |v| v.len,
        .map, .set => |m| m.count,
        .list => |l| l.len,
        .lazy => |s| try lazy.len(vm, s),
        .sorted_map, .sorted_set => |t| t.count(),
        inline .array, .buffer => |x| x.len,
        else => return error.TypeMismatch,
    };
    try vm.push(.{ .int = @intCast(n) });
}
/// ( coll -- i )  where the item `pop` would take is; -1 if there is none
fn topIndex(vm: *Vm) Error!void {
    if (vm.stack.getLastOrNull()) |top| if ((top == .list and top.list.len > 0) or top == .lazy) {
        _ = try vm.pop();
        return vm.push(.{ .int = 0 });
    };
    try length(vm);
    try vm.push(.{ .int = try vm.popInt() - 1 });
}
/// ( s start len -- sub )
fn substr(vm: *Vm) Error!void {
    const n = try vm.popInt();
    const start = try vm.popInt();
    const s = try vm.popStr();
    if (start < 0 or n < 0) return error.OutOfRange;
    const lo: usize = @intCast(start);
    const cnt: usize = @intCast(n);
    if (lo > s.len or cnt > s.len - lo) return error.OutOfRange;
    try vm.push(.{ .str = s[lo .. lo + cnt] });
}
fn toStr(vm: *Vm) Error!void {
    const v = try vm.pop();
    try lazy.show(vm, v);
    try vm.push(.{ .str = try @import("strings.zig").of(vm, v) });
}
fn strToInt(vm: *Vm) Error!void {
    const s = try vm.popStr();
    const n = std.fmt.parseInt(i64, s, 10) catch return vm.push(.{ .@"error" = try vm.intern("invalid-number") });
    try vm.push(.{ .int = n });
}

fn okP(vm: *Vm) Error!void {
    try vm.push(.ok);
}
/// ( str sep -- vec )  the parts between each sep; an empty sep gives every byte
fn splitP(vm: *Vm) Error!void {
    const sep = try vm.popStr();
    const s = try vm.popStr();
    var parts: std.ArrayList(Value) = .empty;
    if (sep.len == 0) {
        for (0..s.len) |i| try parts.append(vm.a, .{ .str = s[i..][0..1] });
    } else {
        var it = std.mem.splitSequence(u8, s, sep);
        while (it.next()) |p| try parts.append(vm.a, .{ .str = p });
    }
    try vm.push(try vecValue(vm, try Vec.fromSlice(vm.a, parts.items)));
}
/// ( vec sep -- str )
fn joinP(vm: *Vm) Error!void {
    const sep = try vm.popStr();
    const v = try popVec(vm);
    var out: std.ArrayList(u8) = .empty;
    for (0..v.len) |i| {
        const x = v.get(i);
        if (x != .str) return error.TypeMismatch;
        if (i != 0) try out.appendSlice(vm.a, sep);
        try out.appendSlice(vm.a, x.str);
    }
    try vm.push(.{ .str = out.items });
}
/// ( str -- str )
fn trimP(vm: *Vm) Error!void {
    try vm.push(.{ .str = std.mem.trim(u8, try vm.popStr(), " \t\r\n") });
}
/// ( -- line )  without its newline; `error.end-of-input` when there is no more
fn readLine(vm: *Vm) Error!void {
    try vm.out.flush();
    const line = try readRawLine(vm.input, vm.a) orelse return vm.push(.{ .@"error" = try vm.intern("end-of-input") });
    try vm.push(.{ .str = line });
}
/// The next line of `fd`, without its newline and of any length; null at the end. A byte
/// at a time, so that nothing past the line is taken: the prompt and `read-line` share
/// their input.
pub fn readRawLine(fd: std.posix.fd_t, a: std.mem.Allocator) Error!?[]u8 {
    var line: std.ArrayList(u8) = .empty;
    var byte: [1]u8 = undefined;
    while (true) {
        const n = std.c.read(fd, &byte, 1);
        if (n < 0) return error.FileFailed;
        if (n == 0) {
            if (line.items.len == 0) return null;
            break;
        }
        if (byte[0] == '\n') break;
        try line.append(a, byte[0]);
    }
    return line.items;
}
/// ( -- vec )  what the program was given on its command line
fn argsP(vm: *Vm) Error!void {
    var v: Vec = .empty;
    for (vm.args) |x| v = try v.push(vm.a, .{ .str = x });
    try vm.push(try vecValue(vm, v));
}
/// ( n -- )  end the program with this status
fn exitP(vm: *Vm) Error!void {
    vm.exit_code = std.math.cast(u8, try vm.popInt()) orelse return error.OutOfRange;
    return error.Quit;
}
/// ( path -- )  run a source file; a relative path is from the file that says `load`
fn loadP(vm: *Vm) Error!void {
    const file = try basics.find(vm, try vm.popStr());
    try vm.load(file.path, file.src);
}

// ---------------------------------------------------------------- output --

fn dot(vm: *Vm) Error!void {
    try print(vm);
    try vm.out.writeByte(' ');
}
fn print(vm: *Vm) Error!void {
    const v = try vm.pop();
    try lazy.show(vm, v);
    if (bodyOf(v)) |body| return vm.out.writeAll(body);
    try vm_mod.writeValue(vm.out, v, false);
}
/// What `'name .` shows: the body of the definition `name`, as it was written. Null for any
/// other value, and for a word with no source.
fn bodyOf(v: Value) ?[]const u8 {
    if (v != .quot or v.quot.curried.len != 0) return null;
    const ops = v.quot.code.ops;
    if (ops.len != 1 or ops[0] != .call) return null;
    const source = ops[0].call.source;
    // after `: name` and its signature, up to the last `;`
    const name = std.mem.indexOf(u8, source, ops[0].call.name) orelse return null;
    var rest = std.mem.trimStart(u8, source[name + ops[0].call.name.len ..], " \t\r\n");
    if (std.mem.startsWith(u8, rest, "( ")) {
        var deep: usize = 0;
        for (rest, 0..) |c, i| {
            if (c == '(') deep += 1;
            if (c == ')') deep -= 1;
            if (deep == 0) {
                rest = rest[i + 1 ..];
                break;
            }
        }
    }
    const end = std.mem.lastIndexOfScalar(u8, rest, ';') orelse return null;
    return std.mem.trim(u8, rest[0..end], " \t\r\n");
}
fn cr(vm: *Vm) Error!void {
    try vm.out.writeByte('\n');
}
fn emit(vm: *Vm) Error!void {
    const n = try vm.popInt();
    const b = std.math.cast(u8, n) orelse return error.OutOfRange;
    try vm.out.writeByte(b);
}
fn dotS(vm: *Vm) Error!void {
    try vm.out.print("<{d}> ", .{vm.stack.items.len});
    for (vm.stack.items) |v| {
        try vm_mod.writeValue(vm.out, v, true);
        try vm.out.writeByte(' ');
    }
    try vm.out.writeByte('\n');
}

// --------------------------------------------------------------- vectors --

const Vec = vm_mod.Vec;

pub fn vecValue(vm: *Vm, v: Vec) Error!Value {
    const p = try vm.a.create(Vec);
    p.* = v;
    return .{ .vec = p };
}
pub fn popVec(vm: *Vm) Error!*const Vec {
    return switch (try vm.pop()) {
        .vec => |v| v,
        .list => |l| sorted.vecOf(vm, l),
        .lazy => |s| lazy.vecOf(vm, s),
        else => error.TypeMismatch,
    };
}
/// the items in a slice of their own
fn itemsOf(vm: *Vm, v: *const Vec) Error![]Value {
    const out = try vm.a.alloc(Value, v.len);
    v.copyTo(out);
    return out;
}
fn index(i: i64, len_: usize) Error!usize {
    if (i < 0 or i >= len_) return error.OutOfRange;
    return @intCast(i);
}

/// `mark` starts collecting values; `mark>vec` turns everything pushed since into a vector.
fn markP(vm: *Vm) Error!void {
    if (vm.marks.items.len == vm.marks.capacity) return error.StackOverflow;
    vm.marks.appendAssumeCapacity(vm.stack.items.len);
}
fn markVec(vm: *Vm) Error!void {
    const m = vm.marks.pop() orelse return error.Syntax;
    if (m > vm.stack.items.len) return error.StackUnderflow;
    const v = try vecValue(vm, try Vec.fromSlice(vm.a, vm.stack.items[m..]));
    vm.stack.shrinkRetainingCapacity(m);
    try vm.push(v);
}
/// ( seq i -- x )  an item of a vector, array or buffer
/// ( seq n -- seq' )  without the first n of a vector or array, sharing the storage
fn skipP(vm: *Vm) Error!void {
    if (lazy.below(vm, 1)) return lazy.skips(vm);
    const n = try vm.popInt();
    const from: usize = if (n < 0) 0 else @intCast(n);
    switch (try vm.pop()) {
        .vec => |v| try vm.push(try vecValue(vm, try v.skip(vm.a, from))),
        .list => |l| try vm.push(try sorted.listValue(vm, try l.skip(vm.a, from))),
        .array => |x| {
            const rest = try vm.a.create(arrays.Array);
            const gone = @min(from, x.len);
            rest.* = .{ .elem = x.elem, .bytes = x.bytes, .start = x.start + gone, .len = x.len - gone };
            try vm.push(.{ .array = rest });
        },
        else => return error.TypeMismatch,
    }
}
/// ( vec x -- vec' )
/// ( vec -- vec' x )  the last of a vector, the first of a list
fn popLast(vm: *Vm) Error!void {
    if (vm.stack.getLastOrNull()) |top| if (top == .list) {
        const l = top.list;
        if (l.len == 0) return error.OutOfRange;
        _ = try vm.pop();
        try vm.push(try sorted.listValue(vm, try l.skip(vm.a, 1)));
        return vm.push(l.get(0));
    };
    if (vm.stack.getLastOrNull()) |top| if (top == .lazy) {
        const e = try lazy.at(vm, top.lazy) orelse return error.OutOfRange;
        _ = try vm.pop();
        try vm.push(.{ .lazy = e.next });
        return vm.push(e.first);
    };
    const v = try popVec(vm);
    if (v.len == 0) return error.OutOfRange;
    const x = v.get(v.len - 1);
    try vm.push(try vecValue(vm, try v.pop(vm.a)));
    try vm.push(x);
}
/// ( vec i x -- vec' ) or ( map key x -- map' )
fn assoc(vm: *Vm) Error!void {
    const x = try vm.pop();
    const key = try vm.pop();
    switch (try vm.pop()) {
        .vec => |v| {
            if (key != .int) return error.TypeMismatch;
            try vm.push(try vecValue(vm, try v.set(vm.a, try index(key.int, v.len), x)));
        },
        .map => |m| {
            if (!vm_mod.isKey(key)) return error.TypeMismatch;
            try vm.push(try mapValue(vm, try m.put(vm.a, key, x)));
        },
        .list => |l| {
            if (key != .int) return error.TypeMismatch;
            try vm.push(try sorted.listValue(vm, try l.set(vm.a, try index(key.int, l.len), x)));
        },
        .sorted_map => |t| try vm.push(try sorted.mapValue(vm, try sorted.put(vm, t.*, key, x))),
        .array => |a| {
            if (key != .int) return error.TypeMismatch;
            const i = try index(key.int, a.len);
            const changed = try arrays.copy(vm.a, a.*);
            try changed.set(i, x);
            try vm.push(.{ .array = changed });
        },
        .record => |r| {
            if (key != .kw or r.type.is_union) return error.TypeMismatch;
            const i = r.type.find(key.kw) orelse return error.OutOfRange;
            try r.type.check(i, x);
            const items = try vm.a.dupe(Value, r.values);
            items[i] = x;
            try vm.push(try recordValue(vm, r.type, items));
        },
        else => return error.TypeMismatch,
    }
}

threadlocal var prng: std.Random.DefaultPrng = .init(0x6d75);
/// a seed for a new thread, drawn from this one's numbers: each thread has a sequence of
/// its own, and after `seed` the same ones again
pub fn drawSeed() u64 {
    return prng.random().int(u64);
}
pub fn setSeed(s: u64) void {
    prng = .init(s);
}
/// the next random number, in millionths: 0 to 999999
fn randomMillionths() i64 {
    return prng.random().intRangeLessThan(i64, 0, 1_000_000);
}
/// ( -- r )  a rational in [0, 1), a millionth at a time
fn randomP(vm: *Vm) Error!void {
    const n = randomMillionths();
    try vm.push(.{ .rat = rational.make(n, 1_000_000) catch unreachable });
}
/// ( n -- )  start the random numbers from n: the same n gives the same numbers
fn seedP(vm: *Vm) Error!void {
    prng = .init(@bitCast(try vm.popInt()));
}

// ------------------------------------------------------------------ boxes --

/// ( x -- box )
fn newBox(vm: *Vm) Error!void {
    const v = try vm.pop();
    const b = try vm.a.create(Value);
    b.* = v;
    try vm.push(.{ .box = b });
}
fn popBox(vm: *Vm) Error!*Value {
    return switch (try vm.pop()) {
        .box => |b| b,
        else => error.TypeMismatch,
    };
}
/// ( box -- x )
fn unbox(vm: *Vm) Error!void {
    try vm.push((try popBox(vm)).*);
}
/// ( x box -- )
fn setBox(vm: *Vm) Error!void {
    const b = try popBox(vm);
    b.* = try vm.pop();
}

// ------------------------------------------------------------------- maps --

const Map = vm_mod.Map;

pub fn mapValue(vm: *Vm, m: Map) Error!Value {
    const p = try vm.a.create(Map);
    p.* = m;
    return .{ .map = p };
}
fn popMap(vm: *Vm) Error!*const Map {
    return switch (try vm.pop()) {
        .map => |m| m,
        else => error.TypeMismatch,
    };
}
fn popKey(vm: *Vm) Error!Value {
    const k = try vm.pop();
    if (!vm_mod.isKey(k)) return error.TypeMismatch;
    return k;
}
/// keys and values in turn
fn mapOf(vm: *Vm, items: []const Value) Error!Value {
    if (items.len % 2 != 0) return error.OutOfRange;
    var m: Map = .empty;
    var i: usize = 0;
    while (i < items.len) : (i += 2) {
        if (!vm_mod.isKey(items[i])) return error.TypeMismatch;
        m = try m.put(vm.a, items[i], items[i + 1]);
    }
    return mapValue(vm, m);
}
/// ( { k1 v1 k2 v2 ... } -- map )
fn toMap(vm: *Vm) Error!void {
    try vm.push(try mapOf(vm, try itemsOf(vm, try popVec(vm))));
}
/// everything since the mark, keys and values in turn, as a map
fn markMap(vm: *Vm) Error!void {
    const mark = vm.marks.pop() orelse return error.Syntax;
    if (mark > vm.stack.items.len) return error.StackUnderflow;
    const m = try mapOf(vm, vm.stack.items[mark..]);
    vm.stack.shrinkRetainingCapacity(mark);
    try vm.push(m);
}
/// ( ... of -- struct )  the fields since the mark; `of` carries the declaration
fn markStruct(vm: *Vm) Error!void {
    const of = switch (try vm.pop()) {
        .record => |r| r,
        else => return error.TypeMismatch,
    };
    const t = of.type;
    const mark = vm.marks.pop() orelse return error.Syntax;
    if (mark > vm.stack.items.len) return error.StackUnderflow;
    const given = vm.stack.items[mark..];
    // by name, or by position; with nothing given, every field takes its default
    const named = of.values.len > 0 or given.len == 0;
    if (given.len != if (named) of.values.len else t.fields.len) return error.OutOfRange;
    const values = try vm.a.alloc(Value, t.fields.len);
    if (named) {
        for (values, 0..) |*x, i| {
            x.* = for (of.values, given) |o, v| {
                if (o.int == i) break v;
            } else (if (i < t.defaults.len) t.defaults[i] else null) orelse return error.OutOfRange;
        }
    } else @memcpy(values, given);
    for (values, 0..) |v, i| try t.check(i, v);
    const r = try recordValue(vm, t, values);
    vm.stack.shrinkRetainingCapacity(mark);
    try vm.push(r);
}
/// ( x -- x )  the one value of a named field: exactly one since its mark
fn markOne(vm: *Vm) Error!void {
    const mark = vm.marks.pop() orelse return error.Syntax;
    if (vm.stack.items.len != mark + 1) {
        vm.err_token = "a named field takes one value";
        return error.Failed;
    }
}
pub fn recordValue(vm: *Vm, t: *const vm_mod.records.Type, items: []const Value) Error!Value {
    const r = try vm.a.create(vm_mod.records.Record);
    r.* = .{ .type = t, .values = items };
    return .{ .record = r };
}
/// ( struct field -- x )
fn fieldP(vm: *Vm) Error!void {
    const k = try vm.pop();
    const r = switch (try vm.pop()) {
        .record => |r| r,
        else => return error.TypeMismatch,
    };
    if (k != .kw or r.type.is_union) return error.TypeMismatch;
    try vm.push(r.values[r.type.find(k.kw) orelse return error.OutOfRange]);
}

/// ( -- )  free what nothing can reach any more
fn gcP(vm: *Vm) Error!void {
    try vm.collect();
}
/// ( -- n )  bytes in use
fn memP(vm: *Vm) Error!void {
    const heap = vm.heap orelse return error.Failed;
    try vm.push(.{ .int = @intCast(heap.used) });
}
/// ( map key default -- val )  the value under key, or default
fn atOr(vm: *Vm) Error!void {
    const default = try vm.pop();
    const k = try popKey(vm);
    try vm.push(switch (try vm.pop()) {
        .map => |m| m.get(k),
        .sorted_map => |t| try sorted.find(t, k),
        else => return error.TypeMismatch,
    } orelse default);
}
/// ( map key -- map' )
/// one side of every entry, as a vector
fn side(vm: *Vm, comptime field: enum { key, value }) Error!void {
    if (vm.stack.getLastOrNull()) |top| if (top == .sorted_map) {
        _ = try vm.pop();
        const es = (try sorted.pairs(vm, top)).?;
        defer vm.a.free(es);
        const all = try vm.a.alloc(Value, es.len);
        for (all, es) |*x, e| x.* = if (field == .key) e.key else e.value;
        return vm.push(try vecValue(vm, try Vec.fromSlice(vm.a, all)));
    };
    const m = try popMap(vm);
    const entries = try vm.a.alloc(Map.Entry, m.count);
    m.copyTo(entries);
    const out = try vm.a.alloc(Value, m.count);
    for (out, entries) |*x, e| x.* = if (field == .key) e.key else e.value;
    try vm.push(try vecValue(vm, try Vec.fromSlice(vm.a, out)));
}
/// ( map -- vec )
fn keys(vm: *Vm) Error!void {
    try side(vm, .key);
}
// -------------------------------------------------------- defining words --

/// ( name quot -- )  create or redefine a word at runtime
fn define(vm: *Vm) Error!void {
    const q = try vm.popQuot();
    const name = try vm.popStr();
    try vm.checkName(name);
    if (vm.lex) |lx| try vm.warnIfReplaces(name, lx.tok_start);
    const w = try vm.getOrCreateWord(name);
    w.impl = .{ .closure = q };
    // what `constant` and `variable` make is described by the comment on their line, or above
    w.doc = if (vm.lex) |lx| blk: {
        const doc = help.lineRegion(lx.src, lx.tok_start);
        break :blk if (lx.static) doc else try vm.a.dupe(u8, doc);
    } else "";
    w.pure = false;
    // what made it, on its line, is what `see` shows and `save` writes
    if (vm.lex) |lx| {
        const region = help.lineRegion(lx.src, lx.tok_start);
        const from = @max(@intFromPtr(region.ptr) - @intFromPtr(lx.src.ptr), vm.said);
        const text = std.mem.trim(u8, lx.src[@min(from, lx.pos)..lx.pos], " \t\r\n");
        vm.noteDefined(w, if (lx.static) text else try vm.a.dupe(u8, text));
        vm.said = lx.pos;
    }
    vm.last_def = w;
}
/// ( -- name )  read the next token from the input
fn parseName(vm: *Vm) Error!void {
    const lx = vm.lex orelse return error.Syntax;
    const t = (try lx.next(vm.a)) orelse return error.Syntax;
    switch (t) {
        .word => |w| try vm.push(.{ .str = w }),
        else => return error.Syntax,
    }
}
/// the names a program can write now: the current vocabulary, those in use, the kernel; sorted
pub fn visibleWords(vm: *Vm, a: std.mem.Allocator) ![]const []const u8 {
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var names: std.ArrayList([]const u8) = .empty;
    const chain = [_][]const *vm_mod.Vocab{ &.{vm.current}, vm.order.items, &.{ vm.home, vm.kernel } };
    for (chain) |vs| for (vs) |v| {
        var it = v.words.keyIterator();
        while (it.next()) |k| {
            const visible = vm.lookup(k.*) orelse continue;
            if (visible != v.words.get(k.*).?) continue;
            if ((try seen.getOrPut(a, k.*)).found_existing) continue;
            try names.append(a, k.*);
        }
    };
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lessThan(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lessThan);
    return names.items;
}
fn words(vm: *Vm) Error!void {
    for (try visibleWords(vm, vm.a)) |n| try vm.out.print("{s} ", .{n});
    try vm.out.writeByte('\n');
}
/// Print the search order, first searched first; the kernel is always last.
fn vocabsP(vm: *Vm) Error!void {
    if (vm.current != vm.kernel) try vm.out.print("{s} ", .{vm.current.name});
    for (vm.order.items) |v| try vm.out.print("{s} ", .{v.name});
    const home_said = vm.home == vm.current or vm.home == vm.kernel or std.mem.indexOfScalar(*vm_mod.Vocab, vm.order.items, vm.home) != null;
    if (!home_said) try vm.out.print("{s} ", .{vm.home.name});
    try vm.out.print("{s}\n", .{vm.kernel.name});
}
/// `immediate` ( -- )  the word just defined runs while compiling
fn immediateP(vm: *Vm) Error!void {
    (vm.last_def orelse return error.Syntax).imm = true;
}
/// `private` ( -- )  the word just defined is not exported by `use:`
fn privateP(vm: *Vm) Error!void {
    (vm.last_def orelse return error.Syntax).private = true;
}
/// `pure` ( -- )  refuse the word just defined if anything it runs has an effect
fn pureP(vm: *Vm) Error!void {
    const w = vm.last_def orelse return error.Syntax;
    if (try @import("pure.zig").impurity(vm, w)) |culprit| {
        vm.err_token = try std.fmt.allocPrint(vm.a, "{s} is not pure: {s} has an effect", .{ w.name, culprit });
        return error.Failed;
    }
    w.pure = true;
}
/// `<private` ... `private>`: the words defined between are private
fn privateOpenP(vm: *Vm) Error!void {
    vm.private_mode = true;
}
fn privateCloseP(vm: *Vm) Error!void {
    vm.private_mode = false;
}
/// `postpone name` inside a definition: when that word runs, it compiles `name`.
fn postponeP(vm: *Vm) Error!void {
    const name = try vm.nextWordToken();
    const w = vm.lookup(name) orelse {
        vm.err_token = name;
        return error.UnknownWord;
    };
    try vm.emit(.{ .push = .{ .word = w } });
    try vm.emit(.{ .call = vm.kernel.words.get("compile-word").? });
}
/// ( word -- )  append a call to `word` to the body being compiled
fn compileWord(vm: *Vm) Error!void {
    const w = switch (try vm.pop()) {
        .word => |w| w,
        else => return error.TypeMismatch,
    };
    try vm.emit(.{ .call = w });
}
/// ( x -- )  append a push of x to the body being compiled
fn compileLiteral(vm: *Vm) Error!void {
    try vm.emit(.{ .push = try vm.pop() });
}
/// ( -- name )  the next token, left in the input; "" at its end or before a string
fn peekName(vm: *Vm) Error!void {
    const lx = vm.lex orelse return error.Syntax;
    const start = lx.pos;
    defer lx.pos = start;
    const t = (try lx.next(vm.a)) orelse return vm.push(.{ .str = "" });
    switch (t) {
        .word => |w| try vm.push(.{ .str = w }),
        else => try vm.push(.{ .str = "" }),
    }
}
/// ( msg -- )  stop with an error
fn failP(vm: *Vm) Error!void {
    vm.err_token = try vm.popStr();
    return error.Failed;
}
fn pushNil(vm: *Vm) Error!void {
    try vm.push(.nil);
}
/// ( str -- kw )
fn toKw(vm: *Vm) Error!void {
    const s = try vm.popStr();
    try vm.push(.{ .kw = try vm.intern(s) });
}
/// ( kw -- str )
fn kwToStr(vm: *Vm) Error!void {
    switch (try vm.pop()) {
        .kw => |k| try vm.push(.{ .str = k }),
        else => return error.TypeMismatch,
    }
}
/// ( s -- s' )  lower case, without - _ or spaces: names compared loosely
fn strLoose(vm: *Vm) Error!void {
    const s = try vm.popStr();
    const out = try vm.a.alloc(u8, s.len);
    var n: usize = 0;
    for (s) |c| {
        if (c == '-' or c == '_' or c == ' ') continue;
        out[n] = std.ascii.toLower(c);
        n += 1;
    }
    try vm.push(.{ .str = out[0..n] });
}
/// ( x -- kw )  :i64 :r128 :f64 :bool :str :Quot :Vec :Set :List :SortedMap :SortedSet :LazySeq :Box :Array :Buffer :Map :kw :word :nil, or a struct's name
fn typeOf(vm: *Vm) Error!void {
    const v = try vm.pop();
    try vm.push(.{ .kw = try vm.intern(typeOfName(v)) });
}
fn typeOfName(v: Value) []const u8 {
    return switch (v) {
        // a struct's type is its own name
        .record => |r| r.type.name,
        .int => "i64",
        .rat => "r128",
        .float => "f64",
        .boolean => "bool",
        else => vm_mod.records.typeName(std.meta.activeTag(v)),
    };
}
fn bye(_: *Vm) Error!void {
    return error.Quit;
}
// --------------------------------------------------------- files and time --

/// ( path -- text|error )  a whole file
fn readFile(vm: *Vm) Error!void {
    const path = try vm.popStr();
    const io = vm.io orelse return error.FileFailed;
    const text = Io.Dir.cwd().readFileAlloc(io, path, vm.a, .limited(16 << 20)) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        // a file that cannot be read is something to expect: the word returns it
        else => return vm.push(try errorValue(vm, @errorName(e))),
    };
    try vm.push(.{ .str = text });
}
/// Zig's name for an error as ours: `FileNotFound` is `error.file-not-found`
pub fn errorValue(vm: *Vm, zig_name: []const u8) Error!Value {
    var out: std.ArrayList(u8) = .empty;
    for (zig_name, 0..) |c, i| {
        if (std.ascii.isUpper(c) and i != 0) try out.append(vm.a, '-');
        try out.append(vm.a, std.ascii.toLower(c));
    }
    return .{ .@"error" = try vm.intern(out.items) };
}
/// ( x quot -- x' )  Zig's `catch`: an error is handed to quot, anything else stays
fn catchP(vm: *Vm) Error!void {
    const q = try vm.popQuot();
    switch (try vm.peek()) {
        .@"error" => try vm.callClosure(q),
        .ok => _ = try vm.pop(),
        else => {},
    }
}

/// ( text path -- )  write a file
fn writeFile(vm: *Vm) Error!void {
    const path = try vm.popStr();
    const text = try vm.popStr();
    const io = vm.io orelse return error.FileFailed;
    Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = text }) catch |e| return vm.push(try errorValue(vm, @errorName(e)));
    try vm.push(.ok);
}

/// ( text path -- )  add to the end of a file, made if it is not there
fn appendFile(vm: *Vm) Error!void {
    const path = try vm.popStr();
    const text = try vm.popStr();
    const io = vm.io orelse return error.FileFailed;
    const file = Io.Dir.cwd().createFile(io, path, .{ .truncate = false }) catch |e| return vm.push(try errorValue(vm, @errorName(e)));
    defer file.close(io);
    const end = file.length(io) catch |e| return vm.push(try errorValue(vm, @errorName(e)));
    file.writePositionalAll(io, text, end) catch |e| return vm.push(try errorValue(vm, @errorName(e)));
    try vm.push(.ok);
}

fn sleep(vm: *Vm) Error!void {
    const ms = try vm.popInt();
    if (ms < 0) return error.OutOfRange;
    // in a task, only the task waits
    if (try tasks.sleep(vm, @as(i128, ms) * std.time.ns_per_ms)) return;
    try vm.out.flush();
    const until = nowNs() + @as(i128, ms) * std.time.ns_per_ms;
    try vm.idle(until);
    waitNs(until);
    if (vm.auto != null) @import("auto.zig").start(vm);
}

threadlocal var clock_origin: i128 = 0;
/// a new thread counts from where its parent does
pub fn clock() i128 {
    return clock_origin;
}
pub fn setClock(origin: i128) void {
    clock_origin = origin;
}

pub fn nowNs() i128 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(i128, ts.sec) * std.time.ns_per_s + ts.nsec;
}

/// ( quot -- )  run it, then say how long it took
fn timeP(vm: *Vm) Error!void {
    const q = try vm.popQuot();
    try vm.timed(q);
}

/// ( -- )  now is time 0 for `sleep-until`
fn clockStart(vm: *Vm) Error!void {
    _ = vm;
    startClock();
}
fn startClock() void {
    clock_origin = nowNs();
}

/// ( ms -- )  wait until ms after `clock-start`; at once if that has passed. Waiting for a
/// moment on the clock, not for a length of time, keeps a long run from drifting.
fn sleepUntil(vm: *Vm) Error!void {
    const ms = try vm.popInt();
    const at_ns = clock_origin + @as(i128, ms) * std.time.ns_per_ms;
    if (try tasks.sleepUntil(vm, at_ns)) return;
    try vm.out.flush();
    try vm.idle(at_ns);
    waitNs(at_ns);
    if (vm.auto != null) @import("auto.zig").start(vm);
}
/// ( quot -- )  a new task
fn spawnP(vm: *Vm) Error!void {
    try tasks.spawn(vm, try vm.popQuot());
}
/// ( -- )  let the other tasks that are due run
fn yieldP(vm: *Vm) Error!void {
    try tasks.yield(vm);
}
fn runTasks(vm: *Vm) Error!void {
    try tasks.runAll(vm);
}
/// wait until a moment on the monotonic clock
pub fn waitNs(moment: i128) void {
    const left = moment - nowNs();
    if (left <= 0) return;
    var ts: std.c.timespec = .{
        .sec = @intCast(@divTrunc(left, std.time.ns_per_s)),
        .nsec = @intCast(@rem(left, std.time.ns_per_s)),
    };
    _ = std.c.nanosleep(&ts, null);
}
