const std = @import("std");
const Io = std.Io;
const pastiche = @import("pastiche");

const prompt_name = "pastiche";

/// `pastiche<2> `: the name and the stack depth. A continued input gets `... `
/// right-aligned under it.
fn prompt(out: *Io.Writer, depth: usize, continued: bool) !void {
    if (!continued) return out.print("{s}<{d}> ", .{ prompt_name, depth });
    const width = prompt_name.len + 2 + std.fmt.count("{d}", .{depth}) + 2;
    try out.splatByteAll(' ', width -| 4);
    try out.writeAll("... ");
}

/// A session copied along with its prompts runs as typed: a leading `pastiche<n>`
/// or `...` is not part of the input.
fn stripPrompt(line: []const u8) []const u8 {
    var rest = std.mem.trimStart(u8, line, " \t");
    if (std.mem.startsWith(u8, rest, "...")) {
        rest = rest[3..];
    } else if (std.mem.startsWith(u8, rest, "pastiche<")) {
        const close = std.mem.indexOfScalar(u8, rest, '>') orelse return line;
        for (rest[9..close]) |c| if (!std.ascii.isDigit(c)) return line;
        rest = rest[close + 1 ..];
    } else return line;
    if (rest.len > 0 and (rest[0] == ' ' or rest[0] == '\t')) rest = rest[1..];
    return rest;
}

fn asStrings(a: std.mem.Allocator, args: []const [:0]const u8) ![]const []const u8 {
    const out = try a.alloc([]const u8, args.len);
    for (out, args) |*x, y| x.* = y;
    return out;
}

const usage =
    \\usage: pastiche [-i] [file ...] [-- argument ...]
    \\
    \\With no file, a prompt. Files are run in order; -i goes on at the prompt afterwards.
    \\What follows -- is what `args` gives. A file starting with #! takes all that follows
    \\it as its arguments.
    \\
    \\  --version   print the version
    \\  --help      print this
    \\
;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;

    var out_buf: [4096]u8 = undefined;
    var out_file: Io.File.Writer = .init(.stdout(), io, &out_buf);
    const out = &out_file.interface;
    defer out.flush() catch {};

    var heap: pastiche.Heap = .{};
    defer heap.deinit();
    var vm = try pastiche.Vm.init(heap.allocator(), out);
    vm.heap = &heap;
    vm.io = io;
    try pastiche.loadPrelude(&vm);

    const args = try init.minimal.args.toSlice(arena);
    if (args.len > 1 and std.mem.eql(u8, args[1], "--version")) {
        return out.print("pastiche {s}\n", .{pastiche.version});
    }
    if (args.len > 1 and (std.mem.eql(u8, args[1], "--help") or std.mem.eql(u8, args[1], "-h"))) {
        return out.writeAll(usage);
    }
    // `-i`: run the files, then go on at the prompt
    const interactive = args.len > 1 and std.mem.eql(u8, args[1], "-i");
    var files = args[if (interactive) 2 else @min(args.len, 1)..];
    // what follows `--` is for the program; a `#!` script gets all that follows it
    for (files, 0..) |a, i| if (std.mem.eql(u8, a, "--")) {
        vm.args = try asStrings(arena, files[i + 1 ..]);
        files = files[0..i];
        break;
    };
    if (files.len > 0) {
        for (files, 0..) |path, i| {
            var src: []const u8 = try Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(16 << 20));
            var last = false;
            if (std.mem.startsWith(u8, src, "#!")) {
                // the line stays, empty, so that line numbers hold
                src = src[std.mem.indexOfScalar(u8, src, '\n') orelse src.len ..];
                if (i == 0) {
                    vm.args = try asStrings(arena, files[1..]);
                    last = true;
                }
            }
            vm.dir = std.fs.path.dirname(path) orelse "";
            defer vm.dir = "";
            // a file's `use:` and `in:` end with the file
            const saved = try vm.saveVocabs();
            defer vm.restoreVocabs(saved);
            if (!pastiche.run(&vm, src, path)) {
                try out.flush();
                std.process.exit(if (vm.quit) vm.exit_code else 1);
            }
            if (vm.incomplete()) {
                try out.print("{s}: unterminated definition, quotation or bracket\n", .{path});
                try out.flush();
                std.process.exit(1);
            }
            if (last) break;
        }
        try out.flush();
        if (!interactive) {
            return;
        }
    }

    // REPL
    var in_buf: [4096]u8 = undefined;
    var in_file: Io.File.Reader = .init(.stdin(), io, &in_buf);
    const in = &in_file.interface;
    var cap: Io.Writer.Allocating = .init(std.heap.page_allocator);
    defer cap.deinit();
    // An error resets the VM; the vocabularies in use go back to what they were before the input.
    var saved = try vm.saveVocabs();
    const tty = pastiche.line.isTty();
    if (tty) pastiche.line.init(&vm);
    while (true) {
        const line = blk: {
            if (tty) {
                // readline shows the prompt, and keeps history and completes words
                var pbuf: [64]u8 = undefined;
                var pw: Io.Writer = .fixed(&pbuf);
                try prompt(&pw, vm.stack.items.len, vm.incomplete());
                pbuf[pw.end] = 0;
                try out.flush();
                break :blk (try pastiche.line.readLine(arena, pbuf[0..pw.end :0])) orelse break;
            }
            try prompt(out, vm.stack.items.len, vm.incomplete());
            try out.flush();
            break :blk (in.takeDelimiter('\n') catch break) orelse break;
        };
        const owned = try arena.dupe(u8, stripPrompt(line));
        if (!vm.incomplete() and std.mem.trim(u8, owned, " \t\r").len == 0) continue;
        // What the input prints is collected, so `ok` can go on a line of its own.
        cap.clearRetainingCapacity();
        vm.out = &cap.writer;
        if (!vm.incomplete()) saved = try vm.saveVocabs();
        const ok = pastiche.run(&vm, owned, "error");
        if (!ok) vm.restoreVocabs(saved);
        vm.out = out;
        const printed = cap.written();
        try out.writeAll(printed);
        if (printed.len > 0 and printed[printed.len - 1] != '\n') try out.writeByte('\n');
        if (ok and !vm.incomplete()) try out.writeAll("ok\n");
        if (vm.quit) {
            try out.flush();
            std.process.exit(vm.exit_code);
        }
    }
    try out.writeByte('\n');
}

test "a copied session runs as typed" {
    const t = std.testing;
    try t.expectEqualStrings("1 2 +", stripPrompt("pastiche<0> 1 2 +"));
    try t.expectEqualStrings("+ ;", stripPrompt("   ... + ;"));
    try t.expectEqualStrings("x", stripPrompt("pastiche<12>\tx"));
    try t.expectEqualStrings("pastiche<x> 1", stripPrompt("pastiche<x> 1")); // not a prompt
    try t.expectEqualStrings("1 2 +", stripPrompt("1 2 +"));
    try t.expectEqualStrings("", stripPrompt("pastiche<3>"));
}

test "the prompt shows the stack depth; a continued input lines up under it" {
    const t = std.testing;
    var aw: Io.Writer.Allocating = .init(t.allocator);
    defer aw.deinit();
    try prompt(&aw.writer, 0, false);
    try t.expectEqualStrings("pastiche<0> ", aw.written());
    aw.clearRetainingCapacity();
    try prompt(&aw.writer, 12, false);
    try t.expectEqualStrings("pastiche<12> ", aw.written());
    aw.clearRetainingCapacity();
    try prompt(&aw.writer, 2, true);
    try t.expectEqualStrings("         ... ", aw.written());
}
