//! Tokenizer. Whitespace-separated words, "string literals", and a few
//! single-character delimiter words. It gives no meaning to any of them: the
//! compiler looks every word up in the current vocabularies.
const std = @import("std");
const arrays = @import("arrays.zig");
const Allocator = std.mem.Allocator;

pub const Token = union(enum) {
    word: []const u8,
    string: []const u8,
};

pub const LexError = error{ OutOfMemory, UnterminatedString };

/// These are words of their own even without surrounding spaces, so `[1 2 3]`
/// and `'(1 2 +)` read as they look. What they mean is up to the vocabularies.
fn isDelimiter(c: u8) bool {
    return switch (c) {
        '[', ']', '{', '}', ')' => true,
        else => false,
    };
}

pub const Lexer = struct {
    src: []const u8,
    pos: usize = 0,
    /// `src` stays in memory as long as the VM does
    static: bool = false,
    /// where the token last read began
    tok_start: usize = 0,

    fn isSpace(c: u8) bool {
        return c == ' ' or c == '\t' or c == '\n' or c == '\r';
    }

    pub fn next(self: *Lexer, a: Allocator) LexError!?Token {
        while (self.pos < self.src.len and isSpace(self.src[self.pos])) self.pos += 1;
        if (self.pos >= self.src.len) return null;
        self.tok_start = self.pos;

        const c = self.src[self.pos];
        // `(` in the middle of a word is part of it, as in `kernel/(`
        if (isDelimiter(c) or c == '(') {
            self.pos += 1;
            return .{ .word = self.src[self.pos - 1 .. self.pos] };
        }
        // `'(` opens a quotation, `'[` a data list
        if (c == '\'' and self.pos + 1 < self.src.len and (self.src[self.pos + 1] == '(' or self.src[self.pos + 1] == '[')) {
            self.pos += 2;
            return .{ .word = self.src[self.pos - 2 .. self.pos] };
        }
        // `#name{` opens a struct
        if (c == '#') {
            var end = self.pos + 1;
            while (end < self.src.len and !isSpace(self.src[end]) and !isDelimiter(self.src[end])) end += 1;
            if (end < self.src.len and self.src[end] == '{') {
                const start = self.pos;
                self.pos = end + 1;
                return .{ .word = self.src[start..self.pos] };
            }
        }
        // `#u8[` opens an array and `*u8[` a buffer
        if (c == '#' or c == '*') {
            var end = self.pos + 1;
            while (end < self.src.len and !isSpace(self.src[end]) and !isDelimiter(self.src[end])) end += 1;
            if (end < self.src.len and self.src[end] == '[' and arrays.elementKind(self.src[self.pos + 1 .. end]) != null) {
                const start = self.pos;
                self.pos = end + 1;
                return .{ .word = self.src[start..self.pos] };
            }
        }
        if (c == '"') return .{ .string = try self.readString(a) };

        const start = self.pos;
        while (self.pos < self.src.len) : (self.pos += 1) {
            const d = self.src[self.pos];
            if (isSpace(d)) break;
            // a delimiter right after `vocab/` belongs to the word: `kernel/{`, `k/{`
            if (isDelimiter(d)) {
                const prev = self.src[self.pos - 1];
                if (!(prev == '/' and self.pos - start > 1)) break;
            }
        }
        return .{ .word = self.src[start..self.pos] };
    }

    /// Skip everything up to and including `delim` (used for `( ... )` comments).
    pub fn skipPast(self: *Lexer, delim: u8) void {
        while (self.pos < self.src.len) {
            const d = self.src[self.pos];
            self.pos += 1;
            if (d == delim) return;
        }
    }

    /// Skip a `( ... )` comment, its `(` already read. Brackets inside it pair up, as in
    /// `( '(a -- b) -- )`; with one left open the comment ends at the first `)`.
    pub fn skipComment(self: *Lexer) void {
        if (commentEnd(self.src, self.pos)) |end| self.pos = end + 1 else self.pos = self.src.len;
    }

    /// Is what follows a `(` a comment, as `( a b -- c )` is, and not a list? It is if there is
    /// a `--` in it that is not in a string, a line comment or other parentheses.
    pub fn isComment(src: []const u8, from: usize) bool {
        var depth: usize = 0;
        var i = from;
        while (i < src.len) {
            const c = src[i];
            const starts = i == from or isSpace(src[i - 1]) or src[i - 1] == '(' or isDelimiter(src[i - 1]);
            const ends = i + 1 >= src.len or isSpace(src[i + 1]);
            if (c == '(') {
                depth += 1;
            } else if (c == ')') {
                if (depth == 0) return false;
                depth -= 1;
            } else if (starts and c == '"') {
                i += 1;
                while (i < src.len and src[i] != '"') i += if (src[i] == '\\') 2 else 1;
            } else if (starts and ends and c == '\\') {
                while (i < src.len and src[i] != '\n') i += 1;
            } else if (depth == 0 and starts and std.mem.startsWith(u8, src[i..], "--") and
                (i + 2 >= src.len or isSpace(src[i + 2]) or src[i + 2] == ')')) return true;
            i += 1;
        }
        return false;
    }

    /// Where the `)` of a comment whose inside starts at `from` is.
    pub fn commentEnd(src: []const u8, from: usize) ?usize {
        var depth: usize = 0;
        for (src[from..], from..) |c, i| {
            if (c == '(') depth += 1;
            if (c != ')') continue;
            if (depth == 0) return i;
            depth -= 1;
        }
        return std.mem.indexOfScalarPos(u8, src, from, ')');
    }

    /// Skip to end of line (used for `\ ...` comments).
    pub fn skipLine(self: *Lexer) void {
        self.skipPast('\n');
    }

    fn readString(self: *Lexer, a: Allocator) LexError![]const u8 {
        self.pos += 1; // opening quote
        var buf: std.ArrayList(u8) = .empty;
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            self.pos += 1;
            switch (c) {
                '"' => return buf.toOwnedSlice(a),
                '\\' => {
                    if (self.pos >= self.src.len) break;
                    const e = self.src[self.pos];
                    self.pos += 1;
                    try buf.append(a, switch (e) {
                        'n' => '\n',
                        't' => '\t',
                        'r' => '\r',
                        '0' => 0,
                        else => e, // \" and \\ and anything else: literal
                    });
                },
                else => try buf.append(a, c),
            }
        }
        return error.UnterminatedString;
    }
};
