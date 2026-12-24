//! `see name` prints a definition, `edit name` opens it in the user's editor and reads it
//! back, and `save "file"` writes what was defined to a file. Each works from the source
//! text kept with the word (`Word.source`) or the type (`Vm.type_sources`).
const std = @import("std");
const Io = std.Io;
const vm_mod = @import("vm.zig");
const root = @import("root.zig");
const Vm = vm_mod.Vm;
const Value = vm_mod.Value;
const Word = vm_mod.Word;
const Code = vm_mod.Code;
const Error = vm_mod.Error;

/// The first line of a saved file: `save` writes over no other file.
const header = "\\ saved by pastiche\n";

extern "c" fn mkdtemp(template: [*:0]u8) ?[*:0]u8;

fn say(vm: *Vm, comptime fmt: []const u8, args: anytype) Error!void {
    vm.out.print(fmt, args) catch return error.Failed;
}

fn fail(vm: *Vm, comptime fmt: []const u8, args: anytype) Error {
    vm.err_token = std.fmt.allocPrint(vm.a, fmt, args) catch return error.OutOfMemory;
    return error.Failed;
}

fn isType(name: []const u8) bool {
    return name.len > 1 and name[0] == ':' and std.ascii.isUpper(name[1]);
}

fn typeSource(vm: *Vm, name: []const u8) ?[]const u8 {
    for (vm.type_sources.items) |t| if (std.mem.eql(u8, t.name, name[1..])) return t.text;
    return null;
}

/// The definition with what was said after its `;`.
fn textOf(vm: *Vm, w: *const Word) Error![]const u8 {
    return std.fmt.allocPrint(vm.a, "{s}{s}{s}{s}\n", .{
        w.source,
        if (w.imm) " immediate" else "",
        // `private` may be part of the line already
        if (w.private) " private" else "",
        if (w.pure) " pure" else "",
    });
}

pub fn see(vm: *Vm) Error!void {
    const name = try vm.nextWordToken();
    if (isType(name)) {
        const text = typeSource(vm, name) orelse return fail(vm, "no declaration of {s} to show", .{name});
        return say(vm, "{s}\n", .{text});
    }
    const w = vm.lookup(name) orelse {
        vm.err_token = name;
        return error.UnknownWord;
    };
    if (w.source.len > 0) return say(vm, "{s}", .{try textOf(vm, w)});
    if (w.impl == .prim or w.impl == .immediate) return say(vm, "{s} is built in\n", .{name});
    return fail(vm, "no source for {s}", .{name});
}

// ------------------------------------------------------------------ edit --

/// The next word of the input, if there is one.
fn optionalName(vm: *Vm) Error!?[]const u8 {
    const lx = vm.lex orelse return error.Syntax;
    const t = (try lx.next(vm.a)) orelse return null;
    return switch (t) {
        .word => |w| w,
        else => error.Syntax,
    };
}

fn vocabOf(vm: *Vm, w: *const Word) []const u8 {
    var it = vm.vocabs.valueIterator();
    while (it.next()) |v| if (v.*.words.get(w.name) == w) return v.*.name;
    return "kernel";
}

fn editorCommand(vm: *Vm) []const u8 {
    if (vm.editor) |e| return e;
    for ([_][*:0]const u8{ "VISUAL", "EDITOR" }) |key| if (std.c.getenv(key)) |v| {
        const s = std.mem.span(v);
        if (s.len > 0) return s;
    };
    return "vi";
}

/// Let the editor at `text`, and give back what it left.
fn inEditor(vm: *Vm, text: []const u8) Error![]const u8 {
    const io = vm.io orelse return error.FileFailed;
    const tmp = if (std.c.getenv("TMPDIR")) |t| std.mem.span(t) else "/tmp";
    // a directory of its own, which no one else can have made or can read
    const dir = try std.fmt.allocPrintSentinel(vm.a, "{s}/pastiche-XXXXXX", .{tmp}, 0);
    if (mkdtemp(dir.ptr) == null) return error.FileFailed;
    const path = try std.fmt.allocPrint(vm.a, "{s}/edit.pstc", .{dir});
    const cwd = Io.Dir.cwd();
    defer {
        cwd.deleteFile(io, path) catch {};
        cwd.deleteDir(io, dir) catch {};
    }
    cwd.writeFile(io, .{ .sub_path = path, .data = text }) catch return error.FileFailed;
    vm.out.flush() catch return error.Failed;
    // through the shell, so that `code --wait` and the like work
    const command = try std.fmt.allocPrint(vm.a, "{s} \"$1\"", .{editorCommand(vm)});
    var child = std.process.spawn(io, .{ .argv = &.{ "/bin/sh", "-c", command, "sh", path } }) catch return fail(vm, "the editor could not be started", .{});
    const end = child.wait(io) catch return fail(vm, "the editor could not be waited for", .{});
    if (end != .exited or end.exited != 0) return fail(vm, "the editor failed: nothing was changed", .{});
    return cwd.readFileAlloc(io, path, vm.a, .limited(1 << 20)) catch error.FileFailed;
}

pub fn edit(vm: *Vm) Error!void {
    if (vm.incomplete() or vm.loading != 0) return fail(vm, "edit is for the prompt", .{});
    const given = try optionalName(vm);
    // the text of an attempt that did not load is taken up again
    const again = vm.edit_failed and (given == null or std.mem.eql(u8, given.?, vm.edit_name));
    const name = if (given) |n| try vm.a.dupe(u8, n) else vm.edit_name;
    if (name.len == 0) return fail(vm, "nothing edited yet: edit name", .{});

    var vocab: []const u8 = vm.current.name;
    var text: []const u8 = undefined;
    if (isType(name)) {
        text = if (typeSource(vm, name)) |t|
            try std.fmt.allocPrint(vm.a, "{s}\n", .{t})
        else
            try std.fmt.allocPrint(vm.a, "struct: {s}  field :Num ;\n", .{name});
    } else if (vm.lookup(name)) |w| {
        vocab = vocabOf(vm, w);
        if (w.source.len > 0) {
            text = try textOf(vm, w);
        } else if (w.impl == .prim or w.impl == .immediate) {
            return fail(vm, "{s} is built in", .{name});
        } else if (w.impl == .undefined) {
            text = try std.fmt.allocPrint(vm.a, ": {s}  ( -- )\n    \n;\n", .{name});
        } else return fail(vm, "no source for {s}", .{name});
    } else text = try std.fmt.allocPrint(vm.a, ": {s}  ( -- )\n    \n;\n", .{name});
    if (again) text = vm.edit_text;

    const new = try inEditor(vm, text);
    vm.edit_name = name;
    if (std.mem.eql(u8, new, text) and !again) return say(vm, "unchanged\n", .{});
    vm.edit_text = new;
    vm.edit_failed = true;
    try loadEdited(vm, vocab, new);
}

/// Run the edited text in the word's own vocabulary. A mistake in it is reported here, and
/// costs neither the stack nor the old definition.
fn loadEdited(vm: *Vm, vocab: []const u8, text: []const u8) Error!void {
    const saved = try vm.saveVocabs();
    defer vm.restoreVocabs(saved);
    const height = vm.stack.items.len;
    const lex = vm.lex;
    try vm.inVocab(vocab);
    vm.load("edit", text) catch |e| switch (e) {
        error.Quit, error.OutOfMemory => return e,
        else => {
            vm.lex = lex;
            vm.abandon(height);
            // where it was is in the line `load` noted
            root.report(vm, e, "error", "");
            vm.load_note = "";
            say(vm, "`edit` takes it up again\n", .{}) catch {};
            return;
        },
    };
    vm.edit_failed = false;
}

// ------------------------------------------------------------------ save --

const Saver = struct {
    vm: *Vm,
    out: std.ArrayList(u8) = .empty,
    /// the words to write, and whether each has been
    words: std.AutoArrayHashMapUnmanaged(*const Word, bool) = .empty,
    used: std.StringHashMapUnmanaged(void) = .empty,
    vocab: []const u8 = "kernel",

    fn line(s: *Saver, comptime fmt: []const u8, args: anytype) Error!void {
        try s.out.print(s.vm.a, fmt, args);
    }

    /// Write `w`, after the words it calls.
    fn word(s: *Saver, w: *const Word) Error!void {
        const done = s.words.getPtr(w) orelse return;
        if (done.*) return;
        done.* = true;
        switch (w.impl) {
            .code => |c| try s.calls(c),
            .closure => |c| {
                try s.calls(c.code);
                for (c.curried) |v| try s.value(v);
            },
            else => {},
        }
        const vocab = vocabOf(s.vm, w);
        if (!std.mem.eql(u8, vocab, s.vocab)) {
            try s.line("\nin: {s}\n", .{vocab});
            s.vocab = vocab;
        }
        try s.line("\n{s}", .{try textOf(s.vm, w)});
    }

    fn calls(s: *Saver, code: *const Code) Error!void {
        for (code.ops) |op| switch (op) {
            .call => |w| {
                if (!s.words.contains(w)) continue;
                try s.word(w);
                // a word of another vocabulary needs that one in the search order
                const from = vocabOf(s.vm, w);
                if (!std.mem.eql(u8, from, "kernel") and !s.used.contains(from)) {
                    try s.used.put(s.vm.a, from, {});
                    try s.line("\nuse: {s}\n", .{from});
                }
            },
            .push => |v| try s.value(v),
            else => {},
        };
    }

    fn value(s: *Saver, v: Value) Error!void {
        if (v != .quot) return;
        try s.calls(v.quot.code);
        for (v.quot.curried) |x| try s.value(x);
    }
};

fn older(_: void, a: *const Word, b: *const Word) bool {
    return a.seq < b.seq;
}

pub fn save(vm: *Vm) Error!void {
    const lx = vm.lex orelse return error.Syntax;
    if (vm.incomplete()) return error.Syntax;
    const path = switch ((try lx.next(vm.a)) orelse return error.Syntax) {
        .string => |p| p,
        else => return fail(vm, "save \"file.pstc\"", .{}),
    };
    const io = vm.io orelse return error.FileFailed;
    if (Io.Dir.cwd().readFileAlloc(io, path, vm.a, .limited(16 << 20))) |old| {
        if (!std.mem.startsWith(u8, old, header)) return fail(vm, "{s} was not written by save, and is left alone", .{path});
    } else |e| if (e != error.FileNotFound) return error.FileFailed;

    var list: std.ArrayList(*const Word) = .empty;
    var it = vm.vocabs.valueIterator();
    while (it.next()) |v| {
        var words = v.*.words.valueIterator();
        while (words.next()) |w| if (w.*.seq != 0 and w.*.source.len > 0) try list.append(vm.a, w.*);
    }
    std.mem.sort(*const Word, list.items, {}, older);

    var s: Saver = .{ .vm = vm };
    try s.line("{s}", .{header});
    for (vm.order.items) |v| if (std.mem.eql(u8, v.name, "math")) {
        try s.line("\nuse: math\n", .{});
        try s.used.put(vm.a, "math", {});
    };
    for (vm.type_sources.items) |t| try s.line("\n{s}\n", .{t.text});
    for (list.items) |w| try s.words.put(vm.a, w, false);
    // one line may have made several words
    var written: std.StringHashMapUnmanaged(void) = .empty;
    for (list.items) |w| {
        if (w.impl == .closure) {
            const seen = try written.getOrPut(vm.a, w.source);
            if (seen.found_existing) continue;
        }
        try s.word(w);
    }
    Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = s.out.items }) catch return error.FileFailed;
    try say(vm, "{d} definitions saved to {s}\n", .{ list.items.len + vm.type_sources.items.len, path });
}
