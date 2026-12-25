//! `pastiche lsp`: a language server over stdin and stdout. It reads a source file the way
//! the compiler does, but runs none of it (`vm.dry`): mistakes, completion, what a word
//! does, where it is defined, and formatting.
const std = @import("std");
const Io = std.Io;
const pastiche = @import("pastiche");
const project = @import("project.zig");
const Vm = pastiche.Vm;
const Json = std.json.Value;

const gpa = std.heap.page_allocator;

const Documents = std.StringHashMapUnmanaged([]u8);

const Position = struct { line: usize, character: usize };
const Range = struct { start: Position, end: Position };

/// Positions count UTF-16 units from the start of the line.
fn position(src: []const u8, offset: usize) Position {
    const off = @min(offset, src.len);
    const start = if (std.mem.lastIndexOfScalar(u8, src[0..off], '\n')) |n| n + 1 else 0;
    var units: usize = 0;
    for (src[start..off]) |c| {
        if (c & 0xc0 != 0x80) units += if (c >= 0xf0) 2 else 1;
    }
    return .{ .line = std.mem.count(u8, src[0..off], "\n"), .character = units };
}

fn offsetOf(src: []const u8, at: Position) usize {
    var off: usize = 0;
    for (0..at.line) |_| off = (std.mem.indexOfScalarPos(u8, src, off, '\n') orelse return src.len) + 1;
    var units: usize = 0;
    while (off < src.len and src[off] != '\n' and units < at.character) {
        units += if (src[off] >= 0xf0) 2 else 1;
        off += 1;
        while (off < src.len and src[off] & 0xc0 == 0x80) off += 1;
    }
    return off;
}

fn isBreak(c: u8) bool {
    return std.ascii.isWhitespace(c) or std.mem.indexOfScalar(u8, "[]{})\"", c) != null;
}

/// The word around `off`, and where it starts and ends.
fn wordAt(src: []const u8, off: usize) struct { usize, usize } {
    var a = off;
    var b = off;
    while (a > 0 and !isBreak(src[a - 1])) a -= 1;
    while (b < src.len and !isBreak(src[b])) b += 1;
    return .{ a, b };
}

fn pathOf(a: std.mem.Allocator, uri: []const u8) ![]const u8 {
    const prefix = "file://";
    if (!std.mem.startsWith(u8, uri, prefix)) return uri;
    const out = try a.dupe(u8, uri[prefix.len..]);
    return std.Uri.percentDecodeInPlace(out);
}

/// A document as the compiler sees it. `failed` is the first mistake, if there is one.
const Reading = struct {
    machine: *project.Machine,
    failed: ?struct { offset: usize, message: []const u8 },

    fn close(r: Reading) void {
        r.machine.destroy();
    }
};

fn read(env: project.Env, path: []const u8, src: []const u8) !Reading {
    var sink: Io.Writer.Discarding = .init(try env.a.alloc(u8, 256));
    const m = try project.Machine.create(env);
    const vm = &m.vm;
    vm.out = &sink.writer;
    defer vm.out = env.out;
    // the source folders of the project the file is in
    var dir = std.fs.path.dirname(path);
    while (dir) |d| : (dir = std.fs.path.dirname(d)) {
        Io.Dir.cwd().access(env.io, try std.fs.path.join(env.a, &.{ d, project.file_name }), .{}) catch continue;
        var quiet = env;
        quiet.out = &sink.writer;
        if (project.read(quiet, d)) |p| {
            vm.search = project.searchPath(quiet, p, .as_is) catch p.source;
        } else |_| {}
        break;
    }
    vm.dir = std.fs.path.dirname(path) orelse "";
    vm.file = path;
    vm.dry = true;
    var out: Reading = .{ .machine = m, .failed = null };
    vm.eval(src) catch |e| {
        if (e != error.Quit) {
            const what = if (vm.type_note.len > 0)
                try std.fmt.allocPrint(env.a, "type mismatch in '{s}': {s}", .{ vm.err_token, vm.type_note })
            else
                try std.fmt.allocPrint(env.a, "{s} (near '{s}')", .{ pastiche.vm.errorMessage(e), vm.err_token });
            // a mistake in a module this one uses is shown at the top, with where it is
            out.failed = if (vm.load_note.len > 0)
                .{ .offset = 0, .message = try std.fmt.allocPrint(env.a, "{s}{s}", .{ what, vm.load_note }) }
            else
                .{ .offset = vm.err_offset, .message = what };
        }
    };
    if (out.failed == null and vm.incomplete()) out.failed = .{ .offset = src.len, .message = "unterminated definition, quotation or bracket" };
    // what was read before a mistake stays known
    vm.builders.clearRetainingCapacity();
    vm.braces.clearRetainingCapacity();
    vm.data.open.clearRetainingCapacity();
    return out;
}

fn send(env: project.Env, message: anytype) !void {
    var body: Io.Writer.Allocating = .init(env.a);
    try std.json.Stringify.value(message, .{}, &body.writer);
    try env.out.print("Content-Length: {d}\r\n\r\n{s}", .{ body.written().len, body.written() });
    try env.out.flush();
}

fn reply(env: project.Env, id: Json, result: anytype) !void {
    try send(env, .{ .jsonrpc = "2.0", .id = id, .result = result });
}

fn publish(env: project.Env, uri: []const u8, src: []const u8) !void {
    const r = try read(env, try pathOf(env.a, uri), src);
    defer r.close();
    const Diagnostic = struct { range: Range, severity: u8, source: []const u8, message: []const u8 };
    var list: std.ArrayList(Diagnostic) = .empty;
    const path = try pathOf(env.a, uri);
    for (r.machine.vm.warnings.items) |w| {
        // those of a module it uses belong to that file
        if (!std.mem.eql(u8, w.file, path)) continue;
        const a, const b = wordAt(src, w.offset);
        try list.append(env.a, .{
            .range = .{ .start = position(src, a), .end = position(src, b) },
            .severity = 2,
            .source = "pastiche",
            .message = w.message,
        });
    }
    if (r.failed) |f| {
        const a, const b = wordAt(src, @min(f.offset, src.len));
        try list.append(env.a, .{
            .range = .{ .start = position(src, a), .end = position(src, @max(b, a)) },
            .severity = 1,
            .source = "pastiche",
            .message = f.message,
        });
    }
    try send(env, .{ .jsonrpc = "2.0", .method = "textDocument/publishDiagnostics", .params = .{ .uri = uri, .diagnostics = list.items } });
}

fn field(v: Json, names: []const []const u8) ?Json {
    var at = v;
    for (names) |n| {
        if (at != .object) return null;
        at = at.object.get(n) orelse return null;
    }
    return at;
}
fn text(v: Json, names: []const []const u8) ?[]const u8 {
    const x = field(v, names) orelse return null;
    return if (x == .string) x.string else null;
}
fn number(v: Json, names: []const []const u8) usize {
    const x = field(v, names) orelse return 0;
    return if (x == .integer and x.integer >= 0) @intCast(x.integer) else 0;
}

fn answer(env: project.Env, documents: *Documents, method: []const u8, id: Json, params: Json) !void {
    const uri = text(params, &.{ "textDocument", "uri" }) orelse return reply(env, id, null);
    const src = documents.get(uri) orelse return reply(env, id, null);
    if (std.mem.eql(u8, method, "textDocument/formatting")) {
        const set = pastiche.fmt.format(env.a, src) catch return reply(env, id, null);
        const Edit = struct { range: Range, newText: []const u8 };
        return reply(env, id, &[_]Edit{.{ .range = .{ .start = .{ .line = 0, .character = 0 }, .end = position(src, src.len) }, .newText = set }});
    }
    const off = offsetOf(src, .{ .line = number(params, &.{ "position", "line" }), .character = number(params, &.{ "position", "character" }) });
    const a, const b = wordAt(src, off);
    const r = try read(env, try pathOf(env.a, uri), src);
    defer r.close();
    const vm = &r.machine.vm;
    if (std.mem.eql(u8, method, "textDocument/completion")) {
        const prefix = src[a..off];
        const Item = struct { label: []const u8, kind: u8 };
        var items: std.ArrayList(Item) = .empty;
        for (try pastiche.visibleWords(vm, env.a)) |name| {
            if (std.mem.startsWith(u8, name, prefix)) try items.append(env.a, .{ .label = name, .kind = 3 });
        }
        return reply(env, id, items.items);
    }
    const word = vm.lookup(src[a..b]) orelse return reply(env, id, null);
    if (std.mem.eql(u8, method, "textDocument/definition")) {
        if (word.file.len == 0) return reply(env, id, null);
        const first: usize = if (word.impl == .code and word.impl.code.lines.len > 0) word.impl.code.lines[0] else word.line;
        const at: Position = .{ .line = first -| 1, .character = 0 };
        return reply(env, id, .{
            .uri = try std.fmt.allocPrint(env.a, "file://{s}", .{word.file}),
            .range = Range{ .start = at, .end = at },
        });
    }
    if (std.mem.eql(u8, method, "textDocument/hover")) {
        var said: Io.Writer.Allocating = .init(env.a);
        try pastiche.describe(vm, word, &said.writer);
        return reply(env, id, .{ .contents = .{ .kind = "plaintext", .value = said.written() } });
    }
    return reply(env, id, null);
}

fn readExactly(into: []u8) !void {
    var n: usize = 0;
    while (n < into.len) {
        const got = std.c.read(0, into[n..].ptr, into.len - n);
        if (got <= 0) return error.EndOfInput;
        n += @intCast(got);
    }
}

pub fn serve(env_all: project.Env) !u8 {
    var documents: Documents = .empty;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var asked_to_stop = false;
    while (true) {
        _ = arena.reset(.retain_capacity);
        var env = env_all;
        env.a = arena.allocator();
        var length: usize = 0;
        while (true) {
            const line = try pastiche.readRawLine(0, env.a) orelse return 1;
            const header = std.mem.trimEnd(u8, line, "\r");
            if (header.len == 0) break;
            if (std.ascii.startsWithIgnoreCase(header, "content-length:")) {
                length = try std.fmt.parseInt(usize, std.mem.trim(u8, header["content-length:".len..], " "), 10);
            }
        }
        if (length > 16 << 20) return 1;
        const body = try env.a.alloc(u8, length);
        readExactly(body) catch return 1;
        const message = std.json.parseFromSliceLeaky(Json, env.a, body, .{}) catch continue;
        const method = text(message, &.{"method"}) orelse continue;
        const id = field(message, &.{"id"});
        const params = field(message, &.{"params"}) orelse .null;
        if (std.mem.eql(u8, method, "initialize")) {
            try reply(env, id orelse .null, .{
                .capabilities = .{
                    .textDocumentSync = 1,
                    .completionProvider = .{ .resolveProvider = false },
                    .hoverProvider = true,
                    .definitionProvider = true,
                    .documentFormattingProvider = true,
                },
                .serverInfo = .{ .name = "pastiche", .version = pastiche.version },
            });
        } else if (std.mem.eql(u8, method, "shutdown")) {
            asked_to_stop = true;
            try reply(env, id orelse .null, null);
        } else if (std.mem.eql(u8, method, "exit")) {
            return if (asked_to_stop) 0 else 1;
        } else if (std.mem.eql(u8, method, "textDocument/didOpen") or std.mem.eql(u8, method, "textDocument/didChange")) {
            const uri = text(params, &.{ "textDocument", "uri" }) orelse continue;
            var src = text(params, &.{ "textDocument", "text" });
            if (field(params, &.{"contentChanges"})) |changes| {
                // the whole text each time, as asked for above
                if (changes == .array and changes.array.items.len > 0) src = text(changes.array.items[changes.array.items.len - 1], &.{"text"});
            }
            const entry = try documents.getOrPut(gpa, uri);
            if (!entry.found_existing) {
                entry.key_ptr.* = try gpa.dupe(u8, uri);
            } else gpa.free(entry.value_ptr.*);
            entry.value_ptr.* = try gpa.dupe(u8, src orelse "");
            try publish(env, uri, entry.value_ptr.*);
        } else if (std.mem.eql(u8, method, "textDocument/didClose")) {
            const uri = text(params, &.{ "textDocument", "uri" }) orelse continue;
            if (documents.fetchRemove(uri)) |kv| {
                gpa.free(kv.key);
                gpa.free(kv.value);
            }
        } else if (id) |request| {
            try answer(env, &documents, method, request, params);
        }
    }
}
