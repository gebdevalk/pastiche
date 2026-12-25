//! The formatter. It sets each line's indentation from what is open above it, drops
//! spaces at the ends of lines and runs of blank lines, and changes nothing else.
const std = @import("std");
const Lexer = @import("lexer.zig").Lexer;
const Allocator = std.mem.Allocator;

const step = 4;

const Kind = enum { open, data_open, define, close, block_open, arms_open, block_else, block_end, arrow, semicolon, plain };

/// A piece of the source: a word, a string or a comment.
const Piece = struct {
    start: usize,
    end: usize,
    kind: Kind = .plain,
    /// how many lists a word such as `((1` opens, or `2))` closes
    opens: u32 = 0,
    closes: u32 = 0,
};

const Frame = struct { line: usize, data: bool, define: bool, block: bool = false,
    /// of a `match` or `cond`
    arms: bool = false,
    /// one past its first `=>`: a line that starts no arm goes on with one
    armed: bool = false };

fn is(a: []const u8, comptime any: []const []const u8) bool {
    inline for (any) |b| if (std.mem.eql(u8, a, b)) return true;
    return false;
}

/// Cut `src` into pieces. In a data list `(` opens a list; elsewhere it starts a comment.
fn pieces(a: Allocator, src: []const u8) ![]Piece {
    var out: std.ArrayList(Piece) = .empty;
    var lx: Lexer = .{ .src = src };
    // whether each open bracket is a data list's
    var data: std.ArrayList(bool) = .empty;
    while (try lx.next(a)) |t| {
        var p: Piece = .{ .start = lx.tok_start, .end = lx.pos };
        const in_data = data.items.len > 0 and data.items[data.items.len - 1];
        switch (t) {
            .string => {},
            .word => |w| {
                if (std.mem.eql(u8, w, "\\")) {
                    lx.skipLine();
                    p.end = lx.pos;
                    while (p.end > p.start and (src[p.end - 1] == '\n' or src[p.end - 1] == '\r')) p.end -= 1;
                } else if (std.mem.eql(u8, w, "(") and !in_data) {
                    lx.skipPast(')');
                    p.end = lx.pos;
                } else if (std.mem.eql(u8, w, "'[")) {
                    p.kind = .data_open;
                } else if (std.mem.eql(u8, w, "'(") or std.mem.eql(u8, w, "{") or std.mem.eql(u8, w, "[") or
                    (w.len > 1 and (w[w.len - 1] == '{' or w[w.len - 1] == '[') and (w[0] == '#' or w[0] == '*')))
                {
                    p.kind = if (in_data) .data_open else .open;
                } else if (is(w, &.{ "]", "}", ")" })) {
                    p.kind = .close;
                } else if (!in_data and is(w, &.{ ":", "::", "struct", "union" })) {
                    p.kind = .define;
                } else if (!in_data and is(w, &.{ "match", "cond" })) {
                    p.kind = .arms_open;
                } else if (!in_data and is(w, &.{ "if", "while", "for", "+for" })) {
                    p.kind = .block_open;
                } else if (!in_data and std.mem.eql(u8, w, "else")) {
                    p.kind = .block_else;
                } else if (!in_data and std.mem.eql(u8, w, "end")) {
                    p.kind = .block_end;
                } else if (!in_data and is(w, &.{ "=>", "when" })) {
                    p.kind = .arrow;
                } else if (!in_data and std.mem.eql(u8, w, ";")) {
                    p.kind = .semicolon;
                } else if (in_data) {
                    for (w) |c| {
                        if (c != '(') break;
                        p.opens += 1;
                    }
                }
            },
        }
        switch (p.kind) {
            .open => try data.append(a, false),
            .data_open => try data.append(a, true),
            .close => _ = data.pop(),
            .block_open, .arms_open, .block_else, .block_end, .arrow => {},
            else => for (0..p.opens) |_| try data.append(a, true),
        }
        try out.append(a, p);
    }
    return out.items;
}

fn apply(a: Allocator, stack: *std.ArrayList(Frame), p: Piece, line: usize) !void {
    switch (p.kind) {
        .open, .data_open, .define => try stack.append(a, .{ .line = line, .data = p.kind == .data_open, .define = p.kind == .define }),
        .close => _ = stack.pop(),
        .block_open, .arms_open => try stack.append(a, .{ .line = line, .data = false, .define = false, .block = true, .arms = p.kind == .arms_open }),
        .block_else => {},
        // elsewhere `end` is a name like any other
        .block_end => if (stack.getLastOrNull()) |f| {
            if (f.block) _ = stack.pop();
        },
        .arrow => if (stack.items.len > 0 and stack.items[stack.items.len - 1].arms) {
            stack.items[stack.items.len - 1].armed = true;
        },
        // `;` ends the definition, and whatever a mistake left open in it
        .semicolon => while (stack.pop()) |f| if (f.define) break,
        .plain => for (0..p.opens) |_| try stack.append(a, .{ .line = line, .data = true, .define = false }),
    }
}

/// Brackets opened on one line indent what follows by one step, not one each.
fn levels(stack: []const Frame) usize {
    var n: usize = 0;
    var last: ?usize = null;
    for (stack) |f| if (f.line != last) {
        n += 1;
        last = f.line;
    };
    return n;
}

/// `src` set out again. `a` should be an arena.
pub fn format(a: Allocator, src: []const u8) ![]const u8 {
    const all = try pieces(a, src);
    var out: std.ArrayList(u8) = .empty;
    var stack: std.ArrayList(Frame) = .empty;
    var next: usize = 0;
    var line_start: usize = 0;
    var line: usize = 0;
    var blank = false;
    // a string or comment that began on an earlier line and goes on
    var inside: usize = 0;
    while (line_start < src.len) : (line += 1) {
        const eol = std.mem.indexOfScalarPos(u8, src, line_start, '\n') orelse src.len;
        const kept = line_start < inside;
        const first = next;
        while (next < all.len and all[next].start < eol) next += 1;
        const here = all[first..next];
        const goes_on = here.len > 0 and here[here.len - 1].end > eol;

        var text: []const u8 = src[line_start..eol];
        if (!goes_on and !(kept and inside > eol)) text = std.mem.trimEnd(u8, text, " \t\r");
        if (!kept) text = std.mem.trimStart(u8, text, " \t");
        if (!kept and text.len == 0) {
            blank = true;
        } else {
            if (blank and out.items.len > 0) try out.append(a, '\n');
            blank = false;
            if (!kept) {
                // a line that starts by closing stands where the opening line stood
                var height = stack.items.len;
                var ends = false;
                var divides = false;
                for (here) |p| {
                    const block = height > 0 and stack.items[height - 1].block;
                    if (p.kind == .block_end and block) {
                        height -= 1;
                        ends = true;
                    } else if (p.kind == .close) {
                        height -|= 1;
                    } else if (p.kind == .semicolon and !ends) {
                        // `end ;` stands under what `end` closes
                        while (height > 0) {
                            height -= 1;
                            if (stack.items[height].define) break;
                        }
                    } else break;
                }
                // `else` stands with the `if` it belongs to
                if (here.len > 0 and here[0].kind == .block_else and height > 0 and stack.items[height - 1].block and !stack.items[height - 1].arms) {
                    height -= 1;
                    divides = true;
                }
                var depth = levels(stack.items[0..height]);
                for (stack.items[0..height], 0..) |frame, at| {
                    if (!frame.armed) continue;
                    // the line that starts an arm stands at the arm's own place
                    // an arrow after `for` or `while` is theirs, not an arm's
                    // and one inside brackets is a quotation's
                    var inside_brackets: usize = 0;
                    const starts = !ends and !divides and at == height - 1 and for (here) |p| {
                        if (p.kind == .block_open or p.kind == .arms_open) break false;
                        if (p.kind == .open) inside_brackets += 1;
                        if (p.kind == .close) inside_brackets -|= 1;
                        if (p.kind == .arrow and inside_brackets == 0) break true;
                    } else false;
                    if (!starts) depth += 1;
                }
                try out.appendNTimes(a, ' ', step * depth);
            }
            try out.appendSlice(a, text);
            try out.append(a, '\n');
        }
        for (here) |p| {
            try apply(a, &stack, p, line);
            inside = @max(inside, p.end);
        }
        line_start = eol + 1;
    }
    // what is formatted must read as what was written
    const after = try pieces(a, out.items);
    if (after.len != all.len) return error.WouldChange;
    for (all, after) |x, y| {
        const was = std.mem.trimEnd(u8, src[x.start..x.end], " \t\r\n");
        const is_now = std.mem.trimEnd(u8, out.items[y.start..y.end], " \t\r\n");
        if (std.mem.startsWith(u8, was, "(")) continue;
        if (!std.mem.eql(u8, was, is_now)) return error.WouldChange;
    }
    return out.items;
}

test "match arms and their end" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const src =
        \\: f ( u -- )
        \\    match
        \\        :a => 1
        \\        :b x =>
        \\            x
        \\    end ;
        \\: g ( end -- ) end . ;
        \\
    ;
    try std.testing.expectEqualStrings(src, try format(arena.allocator(), src));
}

test "blocks indent what is inside them" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const src =
        \\: f ( x -- )
        \\    0 3 for i =>
        \\        i 1 = if
        \\            "a"
        \\        else
        \\            "b"
        \\        end
        \\    end
        \\    match
        \\        :a v =>
        \\            v '( x => x ) map
        \\            0 v for i =>
        \\                i
        \\            end
        \\    end
        \\    cond
        \\        when true => 1
        \\        else => 2
        \\    end ;
        \\
    ;
    try std.testing.expectEqualStrings(src, try format(arena.allocator(), src));
}

test "indentation follows what is open, and nothing else changes" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings(
        \\: f ( n -- )
        \\    '( 1 +
        \\    ) times ;
        \\
        \\[ '( "a
        \\   b" ) ]
        \\'[ (1
        \\    2)
        \\]
        \\
    , try format(a,
        \\  : f ( n -- )
        \\'( 1 +   
        \\        ) times ;
        \\
        \\
        \\   [ '( "a
        \\   b" ) ]
        \\'[ (1
        \\2)
        \\]
    ));
}
