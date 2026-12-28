const std = @import("std");
const Io = std.Io;
const pastiche = @import("pastiche");
const project = @import("project.zig");
const lsp = @import("lsp.zig");

const prompt_name = "pstc";

/// `pstc<2> `: the name and the stack depth. A continued input gets `... `
/// right-aligned under it.
fn prompt(out: *Io.Writer, depth: usize, continued: bool) !void {
    if (!continued) return out.print("{s}<{d}> ", .{ prompt_name, depth });
    const width = prompt_name.len + 2 + std.fmt.count("{d}", .{depth}) + 2;
    try out.splatByteAll(' ', width -| 4);
    try out.writeAll("... ");
}

/// A session copied along with its prompts runs as typed: a leading `pstc<n>`
/// or `...` is not part of the input.
fn stripPrompt(line: []const u8) []const u8 {
    var rest = std.mem.trimStart(u8, line, " \t");
    if (std.mem.startsWith(u8, rest, "...")) {
        rest = rest[3..];
    } else if (std.mem.startsWith(u8, rest, "pstc<")) {
        const close = std.mem.indexOfScalar(u8, rest, '>') orelse return line;
        for (rest[5..close]) |c| if (!std.ascii.isDigit(c)) return line;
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
    \\       pastiche test [file or folder ...]
    \\       pastiche new name
    \\       pastiche run [-- argument ...]
    \\       pastiche check
    \\       pastiche fetch
    \\       pastiche build
    \\       pastiche fmt [--check] [file or folder ...]
    \\       pastiche lsp
    \\
    \\With no file, a prompt. Files are run in order; -i goes on at the prompt afterwards.
    \\What follows -- is what `args` gives. A file starting with #! takes all that follows
    \\it as its arguments.
    \\
    \\`test` runs each file on its own and says which failed; a folder stands for its
    \\.pstc files, and `tests` is the folder when none is named.
    \\
    \\A project is a folder with project.pstc. `new` makes one; in it, `run` calls the word
    \\`main` of its main module, `check` loads every module, `test` runs the tests folder
    \\and `build` writes a standalone program into build/. `use: name` loads the module
    \\name.pstc. A script of one of these names runs as ./name.
    \\
    \\  --version   print the version
    \\  --help      print this
    \\
;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;

    var out_buf: [4096]u8 = undefined;
    var out_file: Io.File.Writer = .initStreaming(.stdout(), io, &out_buf);
    const out = &out_file.interface;
    defer out.flush() catch {};

    const given = try init.minimal.args.toSlice(arena);
    const env: project.Env = .{ .a = arena, .io = io, .out = out };
    // a built program is this one with a project's files at its end
    if (try project.bundled(env)) |found| {
        var bundle = found;
        const status = try project.runBundled(env, &bundle, try asStrings(arena, given[1..]));
        try out.flush();
        std.process.exit(status);
    }
    if (given.len > 1) {
        const status = command(env, given[1], given[2..]) catch |e| switch (e) {
            error.Reported => 1,
            else => return e,
        };
        if (status) |s| {
            try out.flush();
            std.process.exit(s);
        }
    }

    var heap: pastiche.Heap = .{};
    defer heap.deinit();
    var vm = try pastiche.Vm.init(heap.allocator(), out);
    defer vm.deinit();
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
            var src: []const u8 = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(16 << 20)) catch |e| {
                try out.print("pastiche: cannot read {s}: {s}\n", .{ path, @errorName(e) });
                try out.flush();
                std.process.exit(1);
            };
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
            // a task or a thread that failed said so and the rest went on
            if (pastiche.background_failures.load(.monotonic) > 0) std.process.exit(1);
            return;
        }
    }

    // REPL
    // at a prompt inside a project, its modules can be used
    if (files.len == 0) {
        if (try project.findRoot(env)) |root| {
            if (projectSearch(env, root)) |folders| vm.search = folders else |e| if (e != error.Reported) return e;
        }
    }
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
            break :blk (try pastiche.readRawLine(vm.input, arena)) orelse break;
        };
        const owned = try arena.dupe(u8, stripPrompt(line));
        if (!vm.incomplete() and std.mem.trim(u8, owned, " \t\r").len == 0) continue;
        // What the input prints is collected, so `ok` can go on a line of its own.
        cap.clearRetainingCapacity();
        vm.out = &cap.writer;
        vm.console = out;
        vm.capture = &cap;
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

/// what a prompt in the project at `root` can `use:`
fn projectSearch(env: project.Env, root: []const u8) ![]const []const u8 {
    return project.searchPath(env, try project.read(env, root), .verify);
}

/// The commands on a project; null when the word is none of them.
fn command(env: project.Env, name: []const u8, rest: []const [:0]const u8) !?u8 {
    const is = struct {
        fn f(a: []const u8, b: []const u8) bool {
            return std.mem.eql(u8, a, b);
        }
    }.f;
    if (is(name, "test")) return if (try runTests(env, rest)) 0 else 1;
    if (is(name, "run")) {
        const args = if (rest.len > 0 and is(rest[0], "--")) rest[1..] else rest;
        return try project.run(env, try asStrings(env.a, args));
    }
    if (is(name, "new")) {
        if (rest.len != 1) {
            try env.out.writeAll("usage: pastiche new name\n");
            return 1;
        }
        try project.new(env, rest[0]);
        return 0;
    }
    if (is(name, "check")) return try project.check(env);
    if (is(name, "fetch")) return try project.fetch(env);
    if (is(name, "lsp")) return try lsp.serve(env);
    if (is(name, "build")) return try project.build(env);
    if (is(name, "fmt")) return try project.format(env, rest);
    return null;
}

/// The .pstc files of a folder, sorted; a path that is not a folder is a file itself.
fn testFiles(a: std.mem.Allocator, io: Io, path: []const u8, into: *std.ArrayList([]const u8)) !void {
    var dir = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |e| switch (e) {
        // a missing one is reported when it is read
        error.NotDir, error.FileNotFound => return into.append(a, path),
        else => return e,
    };
    defer dir.close(io);
    const from = into.items.len;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".pstc")) continue;
        try into.append(a, try std.fs.path.join(a, &.{ path, entry.name }));
    }
    std.mem.sort([]const u8, into.items[from..], {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.less);
}

/// Run each file in a VM of its own. True when all of them came to their end.
fn runTests(env: project.Env, named: []const [:0]const u8) !bool {
    const a = env.a;
    const io = env.io;
    const out = env.out;
    // in a project the tests can use its modules, and its test folder is the one to run
    const found: ?project.Project = if (try project.findRoot(env)) |root| try project.read(env, root) else null;
    const search: []const []const u8 = if (found) |p| try project.searchPath(env, p, .verify) else &.{};
    var files: std.ArrayList([]const u8) = .empty;
    for (named) |n| try testFiles(a, io, n, &files);
    if (named.len == 0) try testFiles(a, io, if (found) |p| p.tests else "tests", &files);
    var failed: usize = 0;
    for (files.items) |path| {
        var heap: pastiche.Heap = .{};
        defer heap.deinit();
        var vm = try pastiche.Vm.init(heap.allocator(), out);
        defer vm.deinit();
        vm.heap = &heap;
        vm.io = io;
        vm.search = search;
        try pastiche.loadPrelude(&vm);
        const src = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(16 << 20)) catch |e| {
            try out.print("pastiche: cannot read {s}: {s}\nFAIL {s}\n", .{ path, @errorName(e), path });
            failed += 1;
            continue;
        };
        const before = pastiche.background_failures.load(.monotonic);
        vm.dir = std.fs.path.dirname(path) orelse "";
        var ok = pastiche.run(&vm, src, path);
        if (ok and vm.incomplete()) {
            try out.print("{s}: unterminated definition, quotation or bracket\n", .{path});
            ok = false;
        }
        // `0 exit` is a pass too
        if (vm.quit) ok = vm.exit_code == 0;
        if (pastiche.background_failures.load(.monotonic) != before) ok = false;
        try out.print("{s} {s}\n", .{ if (ok) "pass" else "FAIL", path });
        if (!ok) failed += 1;
    }
    try out.print("{d} passed, {d} failed\n", .{ files.items.len - failed, failed });
    return failed == 0;
}

test "a copied session runs as typed" {
    const t = std.testing;
    try t.expectEqualStrings("1 2 +", stripPrompt("pstc<0> 1 2 +"));
    try t.expectEqualStrings("+ ;", stripPrompt("   ... + ;"));
    try t.expectEqualStrings("x", stripPrompt("pstc<12>\tx"));
    try t.expectEqualStrings("pstc<x> 1", stripPrompt("pstc<x> 1")); // not a prompt
    try t.expectEqualStrings("1 2 +", stripPrompt("1 2 +"));
    try t.expectEqualStrings("", stripPrompt("pstc<3>"));
}

test "the prompt shows the stack depth; a continued input lines up under it" {
    const t = std.testing;
    var aw: Io.Writer.Allocating = .init(t.allocator);
    defer aw.deinit();
    try prompt(&aw.writer, 0, false);
    try t.expectEqualStrings("pstc<0> ", aw.written());
    aw.clearRetainingCapacity();
    try prompt(&aw.writer, 12, false);
    try t.expectEqualStrings("pstc<12> ", aw.written());
    aw.clearRetainingCapacity();
    try prompt(&aw.writer, 2, true);
    try t.expectEqualStrings("     ... ", aw.written());
}
