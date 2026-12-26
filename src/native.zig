//! Zig vocabularies: `name.zig` is built into a shared library the first time it is used,
//! and each `pub fn` in it is a word (native_shim.zig). The library is kept in the cache
//! until a source changes; a built program carries it and needs no Zig.
const std = @import("std");
const Io = std.Io;
const vm_mod = @import("vm.zig");
const Vm = vm_mod.Vm;
const Value = vm_mod.Value;
const Error = vm_mod.Error;
const signature = @import("signature.zig");
const arrays = @import("arrays.zig");
const basics = @import("basics.zig");
const abi = @import("native_abi.zig");
const build_options = @import("build_options");

const shim_src = @embedFile("native_shim.zig");
const abi_src = @embedFile("native_abi.zig");
/// words stay for the run and are read by every thread, so they are on no heap
const gpa = std.heap.page_allocator;

pub const Native = struct {
    word: *const abi.Word,
};

fn refuse(vm: *Vm, comptime why: []const u8, args: anytype) Error {
    vm.err_token = std.fmt.allocPrint(vm.a, why, args) catch return error.OutOfMemory;
    return error.Failed;
}

/// Make the words of the vocabulary `name` from `file`, into the current vocabulary.
pub fn load(vm: *Vm, name: []const u8, file: basics.Source) Error!void {
    if (vm.data_only) return refuse(vm, "use: {s}: not in a file that only describes", .{name});
    // a built program carries the library where the source was
    const carried = vm.bundle != null and std.mem.startsWith(u8, file.src, "\x7fELF");
    const path = if (carried) try inMemory(vm, name, file.src) else try compile(vm, name, file);
    const handle = std.c.dlopen(path.ptr, .{ .NOW = true }) orelse
        return refuse(vm, "use: {s}: cannot open {s}", .{ name, path });
    const version = std.c.dlsym(handle, abi.version_symbol) orelse return refuse(vm, "use: {s}: not a vocabulary's library", .{name});
    if (@as(*const fn () callconv(.c) u32, @ptrCast(@alignCast(version)))() != abi.version)
        return refuse(vm, "use: {s}: built by another version of Pastiche", .{name});
    const entry = std.c.dlsym(handle, abi.words_symbol) orelse return refuse(vm, "use: {s}: not a vocabulary's library", .{name});
    var n: usize = 0;
    const list = @as(*const fn (*usize) callconv(.c) [*]const abi.Word, @ptrCast(@alignCast(entry)))(&n);
    for (list[0..n]) |*w| try define(vm, w, file, carried);

    if (!carried) if (vm.found) |found| if (!std.fs.path.isAbsolute(name)) {
        const io = vm.io orelse return;
        const bytes = Io.Dir.cwd().readFileAlloc(io, path, found.a, .limited(64 << 20)) catch
            return refuse(vm, "use: {s}: cannot read {s}", .{ name, path });
        const key = try std.mem.concat(found.a, u8, &.{ name, ".zig" });
        std.mem.replaceScalar(u8, key[0..name.len], '.', '/');
        try found.files.put(found.a, key, bytes);
    };
}

/// the carried library as a file that exists only in memory
fn inMemory(vm: *Vm, name: []const u8, bytes: []const u8) Error![:0]const u8 {
    const fd = std.c.memfd_create("pastiche", 0);
    if (fd < 0) return refuse(vm, "use: {s}: cannot hold its library", .{name});
    var rest = bytes;
    while (rest.len > 0) {
        const n = std.c.write(fd, rest.ptr, rest.len);
        if (n <= 0) return refuse(vm, "use: {s}: cannot hold its library", .{name});
        rest = rest[@intCast(n)..];
    }
    // left open: the loader knows a library by its name
    return std.fmt.allocPrintSentinel(vm.a, "/proc/self/fd/{d}", .{fd}, 0);
}

/// The source and every file it imports or embeds, into the hash.
fn hashSources(vm: *Vm, io: Io, h: *std.crypto.hash.sha2.Sha256, path: []const u8, src: []const u8, seen: *std.StringHashMapUnmanaged(void)) Error!void {
    if ((try seen.getOrPut(vm.a, path)).found_existing) return;
    h.update(path);
    h.update(std.mem.asBytes(&src.len));
    h.update(src);
    for ([_][]const u8{ "@import(\"", "@embedFile(\"" }) |marker| {
        var rest = src;
        while (std.mem.indexOf(u8, rest, marker)) |i| {
            rest = rest[i + marker.len ..];
            const end = std.mem.indexOfScalar(u8, rest, '"') orelse break;
            const other = rest[0..end];
            const p = try std.fs.path.resolvePosix(vm.a, &.{ std.fs.path.dirname(path) orelse ".", other });
            const text = Io.Dir.cwd().readFileAlloc(io, p, vm.a, .limited(16 << 20)) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                // a module of Zig's own, such as std
                else => continue,
            };
            try hashSources(vm, io, h, p, text, seen);
        }
    }
}

fn cacheFolder(vm: *Vm) Error![]const u8 {
    if (std.c.getenv("XDG_CACHE_HOME")) |c| return std.fs.path.join(vm.a, &.{ std.mem.span(c), "pastiche/native" });
    const home = std.c.getenv("HOME") orelse return refuse(vm, "use: no HOME to keep built vocabularies in", .{});
    return std.fs.path.join(vm.a, &.{ std.mem.span(home), ".cache/pastiche/native" });
}

/// The library of `file`, built unless it is there already.
fn compile(vm: *Vm, name: []const u8, file: basics.Source) Error![:0]const u8 {
    const io = vm.io orelse return refuse(vm, "use: {s}: no files here", .{name});
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_ptr = std.c.getcwd(&cwd_buf, cwd_buf.len) orelse return refuse(vm, "use: {s}: no current folder", .{name});
    const source = try std.fs.path.resolvePosix(vm.a, &.{ std.mem.sliceTo(cwd_ptr, 0), file.path });
    const zig: []const u8 = if (std.c.getenv("PASTICHE_ZIG")) |z| std.mem.span(z) else "zig";

    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update(build_options.version);
    h.update(zig);
    h.update(shim_src);
    h.update(abi_src);
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    try hashSources(vm, io, &h, source, file.src, &seen);
    const digest = h.finalResult();
    const hex = std.fmt.bytesToHex(digest[0..16].*, .lower);

    const folder = try std.fs.path.join(vm.a, &.{ try cacheFolder(vm), &hex });
    const lib = try std.fs.path.joinZ(vm.a, &.{ folder, "vocab.so" });
    const dir = Io.Dir.cwd();
    if (dir.access(io, lib, .{})) |_| return lib else |_| {}

    const shim = try std.fs.path.join(vm.a, &.{ folder, "shim.zig" });
    const part = try std.fmt.allocPrintSentinel(vm.a, "{s}.{d}", .{ lib, std.c.getpid() }, 0);
    dir.createDirPath(io, folder) catch return refuse(vm, "use: {s}: cannot write in {s}", .{ name, folder });
    for ([_][2][]const u8{ .{ "shim.zig", shim_src }, .{ "abi.zig", abi_src } }) |f| {
        const p = try std.fs.path.join(vm.a, &.{ folder, f[0] });
        dir.writeFile(io, .{ .sub_path = p, .data = f[1] }) catch return refuse(vm, "use: {s}: cannot write {s}", .{ name, p });
    }
    vm.out.flush() catch return error.Failed;
    const r = std.process.run(vm.a, io, .{ .argv = &.{
        zig,
        "build-lib",
        "-dynamic",
        "-OReleaseSafe",
        "-fstrip",
        "-lc",
        "--dep",
        "vocab",
        try std.mem.concat(vm.a, u8, &.{ "-Mroot=", shim }),
        try std.mem.concat(vm.a, u8, &.{ "-Mvocab=", source }),
        "--name",
        "vocab",
        try std.mem.concat(vm.a, u8, &.{ "-femit-bin=", part }),
    } }) catch |e| return refuse(vm, "use: {s}: cannot run {s}: {s} (set PASTICHE_ZIG)", .{ name, zig, @errorName(e) });
    if (r.term != .exited or r.term.exited != 0) {
        std.debug.print("{s}", .{r.stderr});
        return refuse(vm, "use: {s}: zig could not build {s}", .{ name, file.path });
    }
    if (std.c.rename(part.ptr, lib.ptr) != 0) return refuse(vm, "use: {s}: cannot write {s}", .{ name, lib });
    return lib;
}

fn signatureType(t: abi.Type, result: bool, fallible: bool) signature.T {
    if (result and (fallible or t.optional)) return .any;
    return switch (t.tag) {
        .int, .float => .{ .kind = .num },
        .boolean => .{ .kind = .bool },
        .str => .{ .kind = .str },
        // a string, an array or a buffer
        .bytes => .any,
        .array => if (result) .{ .kind = .array } else .any,
        .buffer => .{ .kind = .buffer },
    };
}

fn define(vm: *Vm, w: *const abi.Word, file: basics.Source, carried: bool) Error!void {
    const name = w.name[0..w.name_len];
    try vm.checkName(name);
    if (vm.kernel.words.contains(name)) if (vm.lex) |lx|
        try vm.warn(lx.tok_start, try std.fmt.allocPrint(vm.a, "`{s}` of {s} hides the built-in word `{s}`", .{ name, std.fs.path.basename(file.path), name }));
    const word = try vm.getOrCreateWord(name);
    word.zig = true;

    const index = vm.natives.items.len;
    const n = try gpa.create(Native);
    n.* = .{ .word = w };
    try vm.natives.append(vm.a, n);
    const ops = try vm.a.dupe(vm_mod.Op, &.{ .{ .push = .{ .int = @intCast(index) } }, .{ .call = vm.kernel.words.get("zig-call").? } });
    const code = try vm.a.create(vm_mod.Code);
    code.* = .{ .ops = ops, .nslots = 0 };
    word.impl = .{ .code = code };

    const sig = try vm.a.create(signature.Sig);
    const in = try vm.a.alloc(signature.T, w.nparams);
    for (in, w.params[0..w.nparams]) |*t, p| t.* = signatureType(p, false, false);
    // one that can only fail or not leaves `ok` or the error
    const nout = if (w.nresults == 0 and w.fallible) 1 else w.nresults;
    const out = try vm.a.alloc(signature.T, nout);
    if (w.nresults == 0) {
        for (out) |*t| t.* = .any;
    } else for (out, w.results[0..w.nresults]) |*t, r| t.* = signatureType(r, true, w.fallible);
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(vm.a, "( ");
    for (in) |t| try text.print(vm.a, "{s} ", .{typeName(t)});
    try text.appendSlice(vm.a, "-- ");
    for (out) |t| try text.print(vm.a, "{s} ", .{typeName(t)});
    try text.appendSlice(vm.a, ")");
    sig.* = .{ .in = in, .out = out, .text = text.items };
    word.sig = sig;
    word.pure = false;
    word.source = try std.fmt.allocPrint(vm.a, "\\ a Zig word of {s}\n{s} {s}", .{ std.fs.path.basename(file.path), name, text.items });
    word.file = try vm.a.dupe(u8, file.path);
    word.line = if (carried) 1 else lineOf(file.src, name);
}

fn typeName(t: signature.T) []const u8 {
    return switch (t) {
        .kind => |k| switch (k) {
            .array => "Array",
            .buffer => "Buffer",
            else => @tagName(k),
        },
        else => "any",
    };
}

/// the line declaring the function a word was made from, or 1
fn lineOf(src: []const u8, word: []const u8) u32 {
    var lines = std.mem.splitScalar(u8, src, '\n');
    var n: u32 = 1;
    while (lines.next()) |line| : (n += 1) {
        const at = std.mem.indexOf(u8, line, "pub fn ") orelse continue;
        const rest = line[at + 7 ..];
        const end = std.mem.indexOfScalar(u8, rest, '(') orelse continue;
        const name = std.mem.trim(u8, rest[0..end], " @\"");
        if (name.len != word.len) continue;
        for (name, word) |x, y| {
            if (x != y and !(x == '_' and y == '-')) break;
        } else return n;
    }
    return 1;
}

fn slotOf(t: abi.Type, v: Value) Error!abi.Slot {
    switch (t.tag) {
        .int => return if (v == .int) .{ .int = v.int } else error.TypeMismatch,
        .float => return .{ .float = vm_mod.number(v) orelse return error.TypeMismatch },
        .boolean => return if (v == .boolean) .{ .int = @intFromBool(v.boolean) } else error.TypeMismatch,
        .str, .bytes, .array, .buffer => {
            if (t.tag == .bytes and v == .str) return .{ .ptr = @constCast(v.str.ptr), .len = v.str.len };
            const x = switch (v) {
                .buffer => |b| b.*,
                .array => |b| if (t.tag == .buffer) return error.TypeMismatch else b.*,
                else => return error.TypeMismatch,
            };
            if (x.elem != arrays.elementKind(@tagName(t.elem)).?) return error.TypeMismatch;
            return .{ .ptr = x.items().ptr, .len = x.len };
        },
    }
}

fn valueOf(vm: *Vm, t: abi.Type, x: abi.Slot) Error!Value {
    if (x.none) return .nil;
    const bytes: []const u8 = if (x.ptr) |p| p[0 .. x.len * arrays.Array.width(arrays.elementKind(@tagName(t.elem)) orelse .u8)] else "";
    return switch (t.tag) {
        .int => .{ .int = x.int },
        .float => .{ .float = x.float },
        .boolean => .{ .boolean = x.int != 0 },
        .str => .{ .str = try vm.a.dupe(u8, bytes) },
        .array, .buffer => blk: {
            const made = try arrays.make(vm.a, arrays.elementKind(@tagName(t.elem)).?, x.len);
            @memcpy(made.bytes, bytes);
            break :blk .{ .array = made };
        },
        .bytes => unreachable,
    };
}

/// `FileNotFound` as Pastiche names errors: `file-not-found`
fn errorName(vm: *Vm, given: []const u8) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (given, 0..) |c, i| {
        const starts = std.ascii.isUpper(c) and i > 0 and (std.ascii.isLower(given[i - 1]) or
            (i + 1 < given.len and std.ascii.isLower(given[i + 1])));
        if (c == '_') {
            try out.append(vm.a, '-');
            continue;
        }
        if (starts and given[i - 1] != '_') try out.append(vm.a, '-');
        try out.append(vm.a, std.ascii.toLower(c));
    }
    return vm.intern(out.items);
}

/// ( args... n -- results... )  what a word made from a Zig function runs
fn call(vm: *Vm) Error!void {
    const n = try vm.popInt();
    if (n < 0 or n >= vm.natives.items.len) return error.OutOfRange;
    const w = vm.natives.items[@intCast(n)].word;
    if (vm.stack.items.len < w.nparams) return error.StackUnderflow;
    const given = vm.stack.items[vm.stack.items.len - w.nparams ..];
    var args: [abi.max_params]abi.Slot = undefined;
    for (args[0..w.nparams], w.params[0..w.nparams], given) |*s, t, v| s.* = try slotOf(t, v);
    var out: [abi.max_results]abi.Slot = @splat(.{});
    // what was printed comes before what the word prints
    vm.out.flush() catch return error.Failed;
    const status = w.call(&args, &out);
    const results = w.results[0..w.nresults];
    var values: [abi.max_results]Value = undefined;
    switch (status) {
        .ok => for (values[0..results.len], results, out[0..results.len]) |*v, t, x| {
            v.* = try valueOf(vm, t, x);
        },
        .failed => values[0] = .{ .@"error" = try errorName(vm, out[0].ptr.?[0..out[0].len]) },
        .out_of_range => return error.OutOfRange,
        .out_of_memory => return error.OutOfMemory,
    }
    vm.stack.shrinkRetainingCapacity(vm.stack.items.len - w.nparams);
    if (status == .failed) return vm.push(values[0]);
    if (results.len == 0 and w.fallible) return vm.push(.ok);
    for (values[0..results.len]) |v| try vm.push(v);
}

pub const Entry = struct { []const u8, *const fn (*Vm) Error!void };
pub const words = [_]Entry{.{ "zig-call", call }};
