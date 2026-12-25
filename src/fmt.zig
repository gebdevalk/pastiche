//! The formatter. It sets each line's indentation from what is open above it, drops
//! spaces at the ends of lines and runs of blank lines, and changes nothing else.
const std = @import("std");
const Lexer = @import("lexer.zig").Lexer;
const Allocator = std.mem.Allocator;

const step = 4;

const Kind = enum { open, data_open, define, close, semicolon, plain };

/// A piece of the source: a word, a string or a comment.
const Piece = struct {
    start: usize,
    end: usize,
    kind: Kind = .plain,
    /// how many lists a word such as `((1` opens, or `2))` closes
    opens: u32 = 0,
    closes: u32 = 0,
};

const Frame = struct { line: usize, data: bool, define: bool };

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
                } else if (!in_data and is(w, &.{ ":", "::", "struct:", "union:" })) {
                    p.kind = .define;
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
                for (here) |p| {
                    if (p.kind == .close) {
                        height -|= 1;
                    } else if (p.kind == .semicolon) {
                        while (height > 0) {
                            height -= 1;
                            if (stack.items[height].define) break;
                        }
                    } else break;
                }
                try out.appendNTimes(a, ' ', step * levels(stack.items[0..height]));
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
