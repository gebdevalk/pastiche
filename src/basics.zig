//! Everyday words that need Zig: text, numbers from text, files, the system and assertions.
const std = @import("std");
const Io = std.Io;
const vm_mod = @import("vm.zig");
const lazy = @import("lazy.zig");
const prims = @import("prims.zig");
const rational = @import("rational.zig");
const options = @import("build_options");
const Vm = vm_mod.Vm;
const Value = vm_mod.Value;
const Error = vm_mod.Error;
const Map = vm_mod.Map;

pub const Entry = struct { []const u8, *const fn (*Vm) Error!void };

pub const entries = [_]Entry{
    .{ "str>num", strToNum },
    .{ "upper", upper },
    .{ "lower", lower },
    .{ "replace", replace },
    .{ "index-of", indexOf },
    .{ "fixed", fixed },
    .{ "pad-left", padLeft },
    .{ "pad-right", padRight },
    .{ "list-dir", listDir },
    .{ "exists?", existsP },
    .{ "delete-file", deleteFile },
    .{ "make-dir", makeDir },
    .{ "env", env },
    .{ "date-time", dateTime },
    .{ "run-program", runProgram },
    .{ "require", require },
    .{ "assert", assert },
    .{ "assert=", assertEqual },
    .{ "browse", browse },
};

// ------------------------------------------------------------------ text --

/// A number written as it is in a program: `42`, `-0.7`, `3/4`.
fn strToNum(vm: *Vm) Error!void {
    const s = try vm.popStr();
    if (std.fmt.parseInt(i64, s, 10)) |n| return vm.push(.{ .int = n }) else |_| {}
    if (rational.decimal(s)) |x| return vm.push(.{ .float = x });
    if (rational.parse(s)) |f| if (rational.make(f.n, f.d)) |r| return vm.push(.{ .rat = r }) else |_| {};
    try vm.push(.{ .@"error" = try vm.intern("invalid-number") });
}

fn upper(vm: *Vm) Error!void {
    const s = try vm.popStr();
    try vm.push(.{ .str = try std.ascii.allocUpperString(vm.a, s) });
}

fn lower(vm: *Vm) Error!void {
    const s = try vm.popStr();
    try vm.push(.{ .str = try std.ascii.allocLowerString(vm.a, s) });
}

fn replace(vm: *Vm) Error!void {
    const new = try vm.popStr();
    const old = try vm.popStr();
    const s = try vm.popStr();
    if (old.len == 0) return error.OutOfRange;
    try vm.push(.{ .str = try std.mem.replaceOwned(u8, vm.a, s, old, new) });
}

/// Where a part is in a string, or an item in a vector; -1 when it is not there.
fn indexOf(vm: *Vm) Error!void {
    const x = try vm.pop();
    const found: ?usize = switch (try vm.pop()) {
        .str => |s| if (x == .str) std.mem.indexOf(u8, s, x.str) else return error.TypeMismatch,
        .vec => |v| for (0..v.len) |i| {
            if (vm_mod.valuesEqual(v.get(i), x)) break i;
        } else null,
        .lazy => |s| try lazy.find(vm, s, x),
        .list => |v| for (0..v.len) |i| {
            if (vm_mod.valuesEqual(v.get(i), x)) break i;
        } else null,
        else => return error.TypeMismatch,
    };
    try vm.push(.{ .int = if (found) |i| @intCast(i) else -1 });
}

fn fixed(vm: *Vm) Error!void {
    const places = try vm.popInt();
    if (places < 0 or places > 20) return error.OutOfRange;
    const n: usize = @intCast(places);
    const text = switch (try vm.pop()) {
        // a whole number keeps every digit
        .int => |i| blk: {
            const zeros = try vm.a.alloc(u8, n);
            @memset(zeros, '0');
            break :blk try std.fmt.allocPrint(vm.a, "{d}{s}{s}", .{ i, if (n > 0) "." else "", zeros });
        },
        .float => |x| try std.fmt.allocPrint(vm.a, "{d:.[1]}", .{ x, n }),
        .rat => |r| try std.fmt.allocPrint(vm.a, "{d:.[1]}", .{ @as(f64, @floatFromInt(r.num)) / @as(f64, @floatFromInt(r.den)), n }),
        else => return error.TypeMismatch,
    };
    try vm.push(.{ .str = text });
}

fn pad(vm: *Vm, left: bool) Error!void {
    const width = try vm.popInt();
    const s = try vm.popStr();
    if (width < 0 or width > 1 << 16) return error.OutOfRange;
    // characters, not bytes, so that columns of accented text line up
    const len = std.unicode.utf8CountCodepoints(s) catch s.len;
    const spaces = try vm.a.alloc(u8, @as(usize, @intCast(width)) -| len);
    @memset(spaces, ' ');
    const parts: [2][]const u8 = if (left) .{ spaces, s } else .{ s, spaces };
    try vm.push(.{ .str = try std.mem.concat(vm.a, u8, &parts) });
}

fn padLeft(vm: *Vm) Error!void {
    try pad(vm, true);
}

fn padRight(vm: *Vm) Error!void {
    try pad(vm, false);
}

// ----------------------------------------------------------------- files --

fn byName(_: void, a: Value, b: Value) bool {
    return std.mem.lessThan(u8, a.str, b.str);
}

fn listDir(vm: *Vm) Error!void {
    const path = try vm.popStr();
    const io = vm.io orelse return error.FileFailed;
    var dir = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |e| return vm.push(try prims.errorValue(vm, @errorName(e)));
    defer dir.close(io);
    var names: std.ArrayList(Value) = .empty;
    var it = dir.iterate();
    while (it.next(io) catch |e| return vm.push(try prims.errorValue(vm, @errorName(e)))) |entry| {
        try names.append(vm.a, .{ .str = try vm.a.dupe(u8, entry.name) });
    }
    std.mem.sort(Value, names.items, {}, byName);
    try vm.push(try prims.vecValue(vm, try vm_mod.Vec.fromSlice(vm.a, names.items)));
}

fn existsP(vm: *Vm) Error!void {
    const path = try vm.popStr();
    const io = vm.io orelse return error.FileFailed;
    const found = if (Io.Dir.cwd().access(io, path, .{})) |_| true else |_| false;
    try vm.push(.{ .boolean = found });
}

fn deleteFile(vm: *Vm) Error!void {
    const path = try vm.popStr();
    const io = vm.io orelse return error.FileFailed;
    Io.Dir.cwd().deleteFile(io, path) catch |e| return vm.push(try prims.errorValue(vm, @errorName(e)));
    try vm.push(.ok);
}

fn makeDir(vm: *Vm) Error!void {
    const path = try vm.popStr();
    const io = vm.io orelse return error.FileFailed;
    Io.Dir.cwd().createDirPath(io, path) catch |e| return vm.push(try prims.errorValue(vm, @errorName(e)));
    try vm.push(.ok);
}

// --------------------------------------------------------------- loading --

pub const Source = struct { path: []const u8, src: []const u8 };

/// The file a `load` or `require` names: as written from the folder of the file asking,
/// then in the project's source folders, in the folders of `$PASTICHE_PATH` and in
/// `~/.local/share/pastiche/lib`. `.pstc` may be left off. A module is looked for in the
/// same folders, but not beside the file asking: its name means one thing from everywhere.
pub fn locate(vm: *Vm, given: []const u8) Error!?Source {
    const absolute = std.fs.path.isAbsolute(given);
    const extensions: []const []const u8 = if (std.fs.path.extension(given).len > 0) &.{""} else &.{ "", ".pstc" };
    // a built program carries its files
    if (vm.bundle) |bundle| if (!absolute) {
        for (extensions) |ext| {
            const name = try std.mem.concat(vm.a, u8, &.{ given, ext });
            const beside = try std.fs.path.resolvePosix(vm.a, &.{ vm.dir, name });
            for ([_][]const u8{ beside, name }) |key| {
                if (bundle.get(key)) |src| return .{ .path = key, .src = src };
            }
        }
    };
    const io = vm.io orelse return null;
    const dirs = try folders(vm, absolute, true);
    for (dirs) |d| for (extensions) |ext| {
        const name = try std.mem.concat(vm.a, u8, &.{ given, ext });
        const file = try readIn(vm, io, d, name, absolute) orelse continue;
        try keep(vm, name, file);
        return file;
    };
    return null;
}

/// where a name is looked for, in the order tried
fn folders(vm: *Vm, absolute: bool, beside: bool) Error![]const []const u8 {
    var dirs: std.ArrayList([]const u8) = .empty;
    if (beside) try dirs.append(vm.a, vm.dir);
    if (!absolute) {
        try dirs.appendSlice(vm.a, vm.search);
        if (std.c.getenv("PASTICHE_PATH")) |p| {
            var it = std.mem.tokenizeScalar(u8, std.mem.span(p), ':');
            while (it.next()) |d| try dirs.append(vm.a, d);
        }
        if (std.c.getenv("HOME")) |h| try dirs.append(vm.a, try std.fs.path.join(vm.a, &.{ std.mem.span(h), ".local/share/pastiche/lib" }));
    }
    return dirs.items;
}

fn readIn(vm: *Vm, io: Io, d: []const u8, name: []const u8, absolute: bool) Error!?Source {
    const path = if (absolute or d.len == 0) name else try std.fs.path.join(vm.a, &.{ d, name });
    const src = Io.Dir.cwd().readFileAlloc(io, path, vm.a, .limited(16 << 20)) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return .{ .path = path, .src = src };
}

/// for `build`: remember a file the program will have to carry
fn keep(vm: *Vm, name: []const u8, file: Source) Error!void {
    const found = vm.found orelse return;
    if (std.fs.path.isAbsolute(name)) return;
    const gop = try found.files.getOrPut(found.a, try found.a.dupe(u8, name));
    if (!gop.found_existing) gop.value_ptr.* = try found.a.dupe(u8, file.src);
}

pub const Module = struct { zig: ?Source = null, pstc: ?Source = null };

/// The files of the module at `base`: `base.zig`, `base.pstc` or both, from the first
/// folder that has either.
pub fn locateModule(vm: *Vm, base: []const u8) Error!Module {
    const zig = try std.mem.concat(vm.a, u8, &.{ base, ".zig" });
    const pstc = try std.mem.concat(vm.a, u8, &.{ base, ".pstc" });
    if (vm.bundle) |bundle| {
        var m: Module = .{};
        if (bundle.get(zig)) |src| m.zig = .{ .path = zig, .src = src };
        if (bundle.get(pstc)) |src| m.pstc = .{ .path = pstc, .src = src };
        if (m.zig != null or m.pstc != null) return m;
    }
    const io = vm.io orelse return .{};
    for (try folders(vm, false, vm.search.len == 0)) |d| {
        // the library, not this source, is what a built program carries (native.zig)
        const m: Module = .{ .zig = try readIn(vm, io, d, zig, false), .pstc = try readIn(vm, io, d, pstc, false) };
        if (m.pstc) |file| try keep(vm, pstc, file);
        if (m.zig != null or m.pstc != null) return m;
    }
    return .{};
}

/// The file a `load` or `require` names; an error when there is none.
pub fn find(vm: *Vm, given: []const u8) Error!Source {
    if (try locate(vm, given)) |file| return file;
    vm.err_token = given;
    return error.FileFailed;
}

/// `load`, but only the first time.
fn require(vm: *Vm) Error!void {
    const file = try find(vm, try vm.popStr());
    if (vm.required.contains(file.path)) return;
    // noted before it runs, so that two files may require each other
    try vm.required.put(vm.a, file.path, {});
    errdefer _ = vm.required.remove(file.path);
    try vm.load(file.path, file.src);
}

// ---------------------------------------------------------------- system --

fn env(vm: *Vm) Error!void {
    const name = try vm.a.dupeZ(u8, try vm.popStr());
    const value = std.c.getenv(name.ptr) orelse return vm.push(.nil);
    try vm.push(.{ .str = try vm.a.dupe(u8, std.mem.span(value)) });
}

const Tm = extern struct {
    sec: c_int,
    min: c_int,
    hour: c_int,
    mday: c_int,
    mon: c_int,
    year: c_int,
    wday: c_int,
    yday: c_int,
    isdst: c_int,
    gmtoff: c_long,
    zone: ?[*:0]const u8,
};
extern "c" fn time(out: ?*c_long) c_long;
extern "c" fn localtime_r(at: *const c_long, out: *Tm) ?*Tm;

fn put(vm: *Vm, m: Map, key: []const u8, v: Value) Error!Map {
    return m.put(vm.a, .{ .kw = try vm.intern(key) }, v);
}

/// The local date and time now.
fn dateTime(vm: *Vm) Error!void {
    const now = time(null);
    var tm: Tm = undefined;
    if (localtime_r(&now, &tm) == null) return error.Failed;
    var m: Map = .{};
    inline for (.{
        .{ "year", tm.year + 1900 }, .{ "month", tm.mon + 1 },  .{ "day", tm.mday },
        .{ "hour", tm.hour },        .{ "minute", tm.min },     .{ "second", tm.sec },
        // Monday is 1, as ISO 8601 has it
        .{ "weekday", @mod(tm.wday + 6, 7) + 1 },
    }) |f| m = try put(vm, m, f[0], .{ .int = f[1] });
    try vm.push(try prims.mapValue(vm, m));
}

/// ( vec -- map )  the program and its arguments, run without a shell
fn runProgram(vm: *Vm) Error!void {
    const v = try prims.popVec(vm);
    if (v.len == 0) return error.OutOfRange;
    const argv = try vm.a.alloc([]const u8, v.len);
    for (argv, 0..) |*a, i| {
        const x = v.get(i);
        if (x != .str) return error.TypeMismatch;
        a.* = x.str;
    }
    const io = vm.io orelse return error.FileFailed;
    vm.out.flush() catch return error.Failed;
    const r = std.process.run(vm.a, io, .{ .argv = argv, .stdout_limit = .limited(16 << 20), .stderr_limit = .limited(1 << 20) }) catch |e| return vm.push(try prims.errorValue(vm, @errorName(e)));
    var m: Map = .{};
    m = try put(vm, m, "out", .{ .str = r.stdout });
    m = try put(vm, m, "err", .{ .str = r.stderr });
    m = try put(vm, m, "status", .{ .int = if (r.term == .exited) r.term.exited else -1 });
    try vm.push(try prims.mapValue(vm, m));
}

// --------------------------------------------------------------- windows --

/// gui/browse.c
extern fn pstc_browse(start: [*:0]const u8, out: [*]u8, cap: usize) c_int;

/// ( dir -- path )  pick a file in a window; nil when it is closed without one
fn browse(vm: *Vm) Error!void {
    const start = try vm.a.dupeZ(u8, try vm.popStr());
    if (!options.gui) {
        vm.err_token = "browse: built without windows, use zig build -Dgui";
        return error.Failed;
    }
    if (options.gui) {
        vm.out.flush() catch return error.Failed;
        var buf: [4096]u8 = undefined;
        switch (pstc_browse(start.ptr, &buf, buf.len)) {
            1 => try vm.push(.{ .str = try vm.a.dupe(u8, std.mem.sliceTo(&buf, 0)) }),
            0 => try vm.push(.nil),
            else => try vm.push(.{ .@"error" = try vm.intern("no-display") }),
        }
    }
}

// ------------------------------------------------------------ assertions --

fn assert(vm: *Vm) Error!void {
    if (try vm.popBool()) return;
    vm.err_token = "assert";
    return error.Failed;
}

fn assertEqual(vm: *Vm) Error!void {
    const expected = try vm.pop();
    const got = try vm.pop();
    if (try lazy.same(vm, got, expected)) return;
    try lazy.show(vm, expected);
    try lazy.show(vm, got);
    var aw: Io.Writer.Allocating = .init(vm.a);
    aw.writer.writeAll("expected ") catch return error.OutOfMemory;
    try vm_mod.writeValue(&aw.writer, expected, true);
    aw.writer.writeAll(", got ") catch return error.OutOfMemory;
    try vm_mod.writeValue(&aw.writer, got, true);
    vm.err_token = aw.written();
    return error.Failed;
}
