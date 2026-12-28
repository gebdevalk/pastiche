//! A typed signature: `( [a] '(a -- b) -- [b] )`. A stack comment made only of types is one,
//! and binds the word; a comment with anything else in it stays a comment.
const std = @import("std");
const types = @import("types.zig");
const records = @import("record.zig");

const Allocator = std.mem.Allocator;
const Kind = types.Kind;

pub const T = union(enum) {
    any,
    /// `num`, `str`, `Map` and the rest: a kind, its contents not said
    kind: Kind,
    /// `a` to `z`: whatever it is, the same wherever the letter stands
    variable: u8,
    /// `[a]`
    vec: *const T,
    /// `#{a}`
    set: *const T,
    /// `<a>`
    box: *const T,
    /// `{k v}`
    map: [2]*const T,
    /// `'(a -- b)`
    quot: *const Sig,
    /// a struct or union, by its name
    record: *const records.Type,
};

pub const Sig = struct {
    in: []const T,
    out: []const T,
    /// as written, with its parentheses
    text: []const u8 = "",
};

pub const Parsed = union(enum) {
    sig: Sig,
    /// not a signature: the first thing in it that is no type, and whether anything in it
    /// could only have been meant as one
    comment: struct { word: []const u8, meant: bool },
};

const names: std.StaticStringMap(Kind) = .initComptime(.{
    .{ "num", .num },       .{ "bool", .bool },     .{ "str", .str },       .{ "kw", .kw },
    .{ "ok", .ok },         .{ "error", .@"error" }, .{ "Vec", .vec },
    // a stack or a queue is a vector, named for how it is used
    .{ "Stack", .vec },     .{ "Queue", .vec },
    // and these are told apart from `Vec`, `Map` and `Set` only while running
    .{ "List", .vec },      .{ "LazySeq", .vec },         .{ "SortedMap", .map }, .{ "SortedSet", .set },
    .{ "Map", .map },       .{ "Set", .set },       .{ "Box", .box },       .{ "Quot", .quot },
    .{ "Array", .array },   .{ "Buffer", .buffer }, .{ "i8", .num },        .{ "i16", .num },
    .{ "i32", .num },       .{ "i64", .num },       .{ "u4", .num },        .{ "u7", .num },
    .{ "u8", .num },        .{ "u16", .num },       .{ "u32", .num },       .{ "u64", .num },
    .{ "f32", .num },       .{ "f64", .num },       .{ "r32", .num },       .{ "r64", .num },       .{ "r128", .num },
});

const Parser = struct {
    a: Allocator,
    structs: *const std.StringHashMapUnmanaged(*const records.Type),
    src: []const u8,
    at: usize = 0,
    bad: []const u8 = "",
    meant: bool = false,

    const Fail = error{ NotAType, OutOfMemory };

    /// the next bracket or word, or null at the end
    fn next(p: *Parser) ?[]const u8 {
        while (p.at < p.src.len and std.ascii.isWhitespace(p.src[p.at])) p.at += 1;
        if (p.at >= p.src.len) return null;
        const start = p.at;
        const rest = p.src[start..];
        for ([_][]const u8{ "#{", "'(", "[", "]", "{", "}", "<", ">", ")" }) |b| {
            if (std.mem.startsWith(u8, rest, b)) {
                p.at += b.len;
                return b;
            }
        }
        while (p.at < p.src.len and !std.ascii.isWhitespace(p.src[p.at]) and
            std.mem.indexOfScalar(u8, "[]{}<>)", p.src[p.at]) == null) p.at += 1;
        return p.src[start..p.at];
    }

    fn boxed(p: *Parser, t: T) Fail!*const T {
        const x = try p.a.create(T);
        x.* = t;
        return x;
    }

    fn one(p: *Parser, token: []const u8) Fail!T {
        const eql = std.mem.eql;
        if (eql(u8, token, "[")) {
            p.meant = true;
            const elem = try p.boxed(try p.item());
            try p.expect("]");
            return .{ .vec = elem };
        }
        if (eql(u8, token, "#{")) {
            p.meant = true;
            const elem = try p.boxed(try p.item());
            try p.expect("}");
            return .{ .set = elem };
        }
        if (eql(u8, token, "<")) {
            p.meant = true;
            const elem = try p.boxed(try p.item());
            try p.expect(">");
            return .{ .box = elem };
        }
        if (eql(u8, token, "{")) {
            p.meant = true;
            const k = try p.boxed(try p.item());
            const v = try p.boxed(try p.item());
            try p.expect("}");
            return .{ .map = .{ k, v } };
        }
        if (eql(u8, token, "'(")) {
            p.meant = true;
            const sig = try p.a.create(Sig);
            sig.* = try p.sides(")");
            return .{ .quot = sig };
        }
        if (eql(u8, token, "any")) {
            p.meant = true;
            return .any;
        }
        if (names.get(token)) |k| {
            p.meant = true;
            return .{ .kind = k };
        }
        if (p.structs.get(token)) |t| {
            p.meant = true;
            return .{ .record = t };
        }
        if (token.len == 1 and std.ascii.isLower(token[0])) return .{ .variable = token[0] };
        p.bad = token;
        return error.NotAType;
    }

    fn item(p: *Parser) Fail!T {
        const token = p.next() orelse return error.NotAType;
        return p.one(token);
    }

    fn expect(p: *Parser, want: []const u8) Fail!void {
        const got = p.next() orelse "";
        if (std.mem.eql(u8, got, want)) return;
        p.bad = got;
        return error.NotAType;
    }

    /// `a b -- c` up to `end`, or to the end of the text
    fn sides(p: *Parser, end: ?[]const u8) Fail!Sig {
        var in: std.ArrayList(T) = .empty;
        var out: std.ArrayList(T) = .empty;
        var after = false;
        while (p.next()) |token| {
            if (end) |e| if (std.mem.eql(u8, token, e)) break;
            if (std.mem.eql(u8, token, "--")) {
                after = true;
                continue;
            }
            // read from the source, not taken from the stack
            if (token[0] == '"') continue;
            const t = try p.one(token);
            try (if (after) &out else &in).append(p.a, t);
        } else if (end != null) return error.NotAType;
        if (!after) return error.NotAType;
        return .{ .in = try in.toOwnedSlice(p.a), .out = try out.toOwnedSlice(p.a) };
    }
};

/// The letters `t` holds, one bit for each.
fn letters(t: T) u26 {
    return switch (t) {
        .variable => |v| @as(u26, 1) << @intCast(v - 'a'),
        .vec, .set, .box => |e| letters(e.*),
        .map => |kv| letters(kv[0].*) | letters(kv[1].*),
        .quot => |s| blk: {
            var all: u26 = 0;
            for (s.in) |x| all |= letters(x);
            for (s.out) |x| all |= letters(x);
            break :blk all;
        },
        .any, .kind, .record => 0,
    };
}

/// Read `text`, a stack comment with its parentheses.
pub fn parse(
    a: Allocator,
    structs: *const std.StringHashMapUnmanaged(*const records.Type),
    text: []const u8,
) error{OutOfMemory}!Parsed {
    var p: Parser = .{ .a = a, .structs = structs, .src = text[1 .. text.len - 1] };
    var sig = p.sides(null) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotAType => {
            // what a type looks like after the bad word counts too
            var rest = std.mem.tokenizeAny(u8, text, " \t\r\n");
            while (rest.next()) |w| if (names.has(w) or p.structs.contains(w)) {
                p.meant = true;
            };
            // what the two sizes of ratio were called
            if (std.mem.eql(u8, p.bad, "ratio")) p.meant = true;
            return .{ .comment = .{ .word = p.bad, .meant = p.meant } };
        },
    };
    // a value of any type cannot come from nowhere: a letter that only goes out is a name
    var given: u26 = 0;
    for (sig.in) |t| given |= letters(t);
    for (sig.out) |t| {
        const loose = letters(t) & ~given;
        if (loose == 0) continue;
        const name = try a.dupe(u8, &.{'a' + @as(u8, @ctz(loose))});
        return .{ .comment = .{ .word = name, .meant = p.meant } };
    }
    sig.text = try a.dupe(u8, text);
    return .{ .sig = sig };
}
