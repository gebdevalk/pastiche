//! Projects: `project.pstc` says what one is made of, and `pastiche new`, `run`, `check`
//! and `build` work on it. A built program is this one with the project's files added at
//! its end.
const std = @import("std");
const Io = std.Io;
const pastiche = @import("pastiche");
const Vm = pastiche.Vm;
const Value = pastiche.Value;

pub const file_name = "project.pstc";

/// Another project this one uses: a folder, or a git repository at one commit.
pub const Dep = struct {
    name: []const u8,
    path: ?[]const u8 = null,
    git: ?[]const u8 = null,
    rev: []const u8 = "",
};

pub const Project = struct {
    /// the folder of project.pstc
    root: []const u8,
    name: []const u8,
    version: []const u8,
    /// the module whose word `main` the program runs
    main: []const u8,
    /// the source folders, joined to the root
    source: []const []const u8,
    tests: []const u8,
    deps: []const Dep,
};

/// What every command needs.
pub const Env = struct {
    a: std.mem.Allocator,
    io: Io,
    out: *Io.Writer,

    fn say(env: Env, comptime fmt: []const u8, args: anytype) !void {
        try env.out.print(fmt, args);
        try env.out.flush();
    }
};

/// A VM with the prelude in, on a heap of its own.
pub const Machine = struct {
    heap: pastiche.Heap = .{},
    vm: Vm = undefined,

    pub fn create(env: Env) !*Machine {
        const m = try env.a.create(Machine);
        m.* = .{};
        m.vm = try Vm.init(m.heap.allocator(), env.out);
        m.vm.heap = &m.heap;
        m.vm.io = env.io;
        try pastiche.loadPrelude(&m.vm);
        return m;
    }

    pub fn destroy(m: *Machine) void {
        m.vm.deinit();
        m.heap.deinit();
    }
};

fn currentFolder(a: std.mem.Allocator) ![]const u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const p = std.c.getcwd(&buf, buf.len) orelse return error.NoCurrentFolder;
    return a.dupe(u8, std.mem.sliceTo(p, 0));
}

fn exists(io: Io, path: []const u8) bool {
    Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

/// The folder at or above the current one that holds project.pstc.
pub fn findRoot(env: Env) !?[]const u8 {
    var dir: []const u8 = try currentFolder(env.a);
    while (true) {
        if (exists(env.io, try std.fs.path.join(env.a, &.{ dir, file_name }))) return dir;
        dir = std.fs.path.dirname(dir) orelse return null;
    }
}

/// Read project.pstc: a program that leaves one map. It is run without files.
pub fn read(env: Env, root: []const u8) !Project {
    const path = try std.fs.path.join(env.a, &.{ root, file_name });
    const src = try Io.Dir.cwd().readFileAlloc(env.io, path, env.a, .limited(1 << 20));
    const m = try Machine.create(env);
    defer m.destroy();
    const vm = &m.vm;
    vm.io = null;
    vm.data_only = true;
    if (!pastiche.run(vm, src, path)) return error.Reported;
    if (vm.stack.items.len != 1 or vm.stack.items[0] != .map) {
        try env.say("{s}: it should leave one map, as in {{ :name \"x\" }}\n", .{path});
        return error.Reported;
    }
    const map = vm.stack.items[0].map;
    const field = struct {
        fn text(e: Env, v: *Vm, mp: anytype, p: []const u8, key: []const u8, default: ?[]const u8) ![]const u8 {
            const found = mp.get(.{ .kw = try v.intern(key) }) orelse if (default) |d| return d else {
                try e.say("{s}: :{s} is missing\n", .{ p, key });
                return error.Reported;
            };
            if (found != .str) {
                try e.say("{s}: :{s} should be a string\n", .{ p, key });
                return error.Reported;
            }
            return e.a.dupe(u8, found.str);
        }
    };
    var source: std.ArrayList([]const u8) = .empty;
    if (map.get(.{ .kw = try vm.intern("source") })) |v| {
        if (v != .vec) {
            try env.say("{s}: :source should be a vector of folders\n", .{path});
            return error.Reported;
        }
        for (0..v.vec.len) |i| {
            const x = v.vec.get(i);
            if (x != .str) {
                try env.say("{s}: :source should be a vector of folders\n", .{path});
                return error.Reported;
            }
            try source.append(env.a, try std.fs.path.join(env.a, &.{ root, x.str }));
        }
    } else try source.append(env.a, try std.fs.path.join(env.a, &.{ root, "src" }));
    var deps: std.ArrayList(Dep) = .empty;
    if (map.get(.{ .kw = try vm.intern("deps") })) |v| {
        const shape = "{s}: :deps is a vector of maps, as in [ {{ :name \"x\" :git \"url\" :rev \"commit\" }} {{ :name \"y\" :path \"../y\" }} ]\n";
        if (v != .vec) {
            try env.say(shape, .{path});
            return error.Reported;
        }
        for (0..v.vec.len) |i| {
            const x = v.vec.get(i);
            if (x != .map) {
                try env.say(shape, .{path});
                return error.Reported;
            }
            var dep: Dep = .{ .name = try field.text(env, vm, x.map, path, "name", null) };
            const folder = try field.text(env, vm, x.map, path, "path", "");
            const url = try field.text(env, vm, x.map, path, "git", "");
            if (!validName(dep.name) or (folder.len == 0) == (url.len == 0)) {
                try env.say(shape, .{path});
                return error.Reported;
            }
            if (folder.len > 0) {
                dep.path = try std.fs.path.resolvePosix(env.a, &.{ root, folder });
            } else {
                dep.git = url;
                dep.rev = try field.text(env, vm, x.map, path, "rev", null);
                if (!safeUrl(url) or !fullHash(dep.rev)) {
                    try env.say("{s}: dependency {s}: :git is a repository's address and :rev a full commit hash\n", .{ path, dep.name });
                    return error.Reported;
                }
            }
            try deps.append(env.a, dep);
        }
    }
    const name = try field.text(env, vm, map, path, "name", null);
    if (!validName(name)) {
        try env.say("{s}: :name is made of letters, digits, - and _\n", .{path});
        return error.Reported;
    }
    return .{
        .root = root,
        .name = name,
        .version = try field.text(env, vm, map, path, "version", "0.0.0"),
        .main = try field.text(env, vm, map, path, "main", "main"),
        .source = source.items,
        .tests = try std.fs.path.join(env.a, &.{ root, try field.text(env, vm, map, path, "test", "tests") }),
        .deps = deps.items,
    };
}

/// The project here, which a command cannot do without.
fn required(env: Env) !Project {
    const root = try findRoot(env) orelse {
        try env.say("no " ++ file_name ++ " here or above; `pastiche new name` starts a project\n", .{});
        return error.Reported;
    };
    return read(env, root);
}

fn validName(name: []const u8) bool {
    if (name.len == 0 or name[0] == '-') return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return false;
    return true;
}

// ---------------------------------------------------------- dependencies --

/// an address git takes as a place, not as an option or a program to run
fn safeUrl(url: []const u8) bool {
    return url.len > 0 and url[0] != '-' and std.mem.indexOf(u8, url, "::") == null;
}

fn fullHash(rev: []const u8) bool {
    if (rev.len != 40 and rev.len != 64) return false;
    for (rev) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}

fn git(env: Env, argv: []const []const u8) ![]const u8 {
    const r = std.process.run(env.a, env.io, .{ .argv = argv }) catch |e| {
        try env.say("cannot run git: {s}\n", .{@errorName(e)});
        return error.Reported;
    };
    if (r.term != .exited or r.term.exited != 0) {
        try env.say("git failed: {s}", .{r.stderr});
        return error.Reported;
    }
    return std.mem.trim(u8, r.stdout, " \r\n");
}

/// Bring a git dependency to its commit in `folder`.
fn fetchOne(env: Env, dep: Dep, folder: []const u8) !void {
    if (!exists(env.io, try std.fs.path.join(env.a, &.{ folder, ".git" }))) {
        if (exists(env.io, folder)) {
            try env.say("{s} is there and is no git repository; move it away\n", .{folder});
            return error.Reported;
        }
        _ = try git(env, &.{ "git", "clone", "--quiet", "--no-checkout", "--", dep.git.?, folder });
    } else {
        _ = try git(env, &.{ "git", "-C", folder, "fetch", "--quiet", "--", dep.git.? });
    }
    _ = try git(env, &.{ "git", "-C", folder, "checkout", "--quiet", "--detach", dep.rev });
    const head = try git(env, &.{ "git", "-C", folder, "rev-parse", "HEAD" });
    if (!std.ascii.eqlIgnoreCase(head, dep.rev)) {
        try env.say("{s}: {s} is not the commit that was asked for\n", .{ dep.name, head });
        return error.Reported;
    }
}

/// The folders modules are looked for in: the project's sources, then those of what it
/// depends on, and of what that depends on. With `fetch`, git repositories are brought in.
/// `verify` also asks git whether each repository is at its commit, and says when one has
/// been edited; `pinned` refuses that; `as_is` runs nothing.
pub fn searchPath(env: Env, p: Project, how: enum { fetch, verify, pinned, as_is }) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    try out.appendSlice(env.a, p.source);
    var seen: std.StringArrayHashMapUnmanaged(Dep) = .empty;
    var queue: std.ArrayList(Dep) = .empty;
    try queue.appendSlice(env.a, p.deps);
    var next: usize = 0;
    while (next < queue.items.len) : (next += 1) {
        const dep = queue.items[next];
        const entry = try seen.getOrPut(env.a, dep.name);
        if (entry.found_existing) {
            const had = entry.value_ptr.*;
            const same = if (dep.path) |x| had.path != null and std.mem.eql(u8, x, had.path.?) else had.git != null and std.mem.eql(u8, dep.rev, had.rev);
            if (same) continue;
            try env.say("two different dependencies are named {s}\n", .{dep.name});
            return error.Reported;
        }
        entry.value_ptr.* = dep;
        const folder = dep.path orelse try std.fs.path.join(env.a, &.{ p.root, "deps", dep.name });
        if (how == .fetch and dep.git != null) {
            try Io.Dir.cwd().createDirPath(env.io, try std.fs.path.join(env.a, &.{ p.root, "deps" }));
            try fetchOne(env, dep, folder);
        }
        if (!exists(env.io, try std.fs.path.join(env.a, &.{ folder, file_name }))) {
            try env.say("dependency {s}: no " ++ file_name ++ " in {s}{s}\n", .{ dep.name, folder, if (dep.git != null) "; run `pastiche fetch`" else "" });
            return error.Reported;
        }
        if (dep.git != null and (how == .verify or how == .pinned)) {
            const head = try git(env, &.{ "git", "-C", folder, "rev-parse", "HEAD" });
            if (!std.ascii.eqlIgnoreCase(head, dep.rev)) {
                try env.say("dependency {s} is at another commit; run `pastiche fetch`\n", .{dep.name});
                return error.Reported;
            }
        }
        if (dep.git != null and how != .as_is) {
            if ((try git(env, &.{ "git", "-C", folder, "status", "--porcelain" })).len > 0) {
                if (how == .pinned) {
                    try env.say("dependency {s} has been edited: {s} is not commit {s}\n", .{ dep.name, folder, dep.rev });
                    return error.Reported;
                }
                // to stderr, so what the program prints stays its own
                std.debug.print("warning: dependency {s} has been edited, and is used as it is in {s}\n", .{ dep.name, folder });
            }
        }
        const sub = try read(env, folder);
        // projects may use one another: a folder counts once
        for (sub.source) |s| {
            for (out.items) |had| {
                if (std.mem.eql(u8, had, s)) break;
            } else try out.append(env.a, s);
        }
        try queue.appendSlice(env.a, sub.deps);
    }
    return out.items;
}

pub fn fetch(env: Env) !u8 {
    const p = try required(env);
    const folders = try searchPath(env, p, .fetch);
    try env.say("{d} source folders ready\n", .{folders.len});
    return 0;
}

/// A module's name must mean one file: two folders that both have it are an error.
fn clashes(env: Env, folders: []const []const u8) !usize {
    var owner: std.StringHashMapUnmanaged([]const u8) = .empty;
    var n: usize = 0;
    for (folders) |folder| {
        var names: std.ArrayList([]const u8) = .empty;
        try modulesIn(env, folder, &names);
        for (names.items) |name| {
            const entry = try owner.getOrPut(env.a, name);
            if (entry.found_existing) {
                try env.say("module {s} is in {s} and in {s}\n", .{ name, entry.value_ptr.*, folder });
                n += 1;
            } else entry.value_ptr.* = folder;
        }
    }
    return n;
}

// ------------------------------------------------------------------- new --

pub fn new(env: Env, name: []const u8) !void {
    if (!validName(name)) {
        try env.say("a project's name is made of letters, digits, - and _\n", .{});
        return error.Reported;
    }
    if (exists(env.io, name)) {
        try env.say("{s} is there already\n", .{name});
        return error.Reported;
    }
    const cwd = Io.Dir.cwd();
    for ([_][]const u8{ "src", "tests" }) |d| try cwd.createDirPath(env.io, try std.fs.path.join(env.a, &.{ name, d }));
    const files = [_][2][]const u8{
        .{ file_name, try std.fmt.allocPrint(env.a,
            \\{{ :name "{s}"
            \\  :version "0.1.0"
            \\  :main "main"
            \\  :source [ "src" ]
            \\  :test "tests" }}
            \\
        , .{name}) },
        .{ "src/main.pstc", "\\ `pastiche run` calls main\nuse: greet\n\n: main ( -- )  \"world\" greeting print cr ;\n" },
        .{ "src/greet.pstc", ": greeting ( name -- text )  \"hello \" swap concat ;\n" },
        .{ "tests/greet.pstc", "use: greet\n\n\"world\" greeting \"hello world\" assert=\n" },
        .{ ".gitignore", "build/\ndeps/\n" },
    };
    for (files) |f| try cwd.writeFile(env.io, .{ .sub_path = try std.fs.path.join(env.a, &.{ name, f[0] }), .data = f[1] });
    try env.say("made {s}: cd {s}, then pastiche run, test, check or build\n", .{ name, name });
}

// ----------------------------------------------------------- run and check --

/// Load the entry module and call its `main`. Returns the status to end with.
fn start(env: Env, vm: *Vm, main_module: []const u8) !u8 {
    const load = try std.fmt.allocPrint(env.a, "use: {s}", .{main_module});
    var ok = pastiche.run(vm, load, "error");
    if (ok) {
        const word = try std.fmt.allocPrint(env.a, "{s}/main", .{main_module});
        if (vm.lookup(word) == null) {
            try env.say("module {s} has no word `main`\n", .{main_module});
            return 1;
        }
        ok = pastiche.run(vm, word, "error");
    }
    try env.out.flush();
    if (vm.quit) return vm.exit_code;
    if (!ok or pastiche.background_failures.load(.monotonic) > 0) return 1;
    return 0;
}

pub fn run(env: Env, args: []const []const u8) !u8 {
    const p = try required(env);
    const m = try Machine.create(env);
    defer m.destroy();
    m.vm.search = try searchPath(env, p, .verify);
    m.vm.args = args;
    return start(env, &m.vm, p.main);
}

/// The modules of a source folder, by name: `.pstc` files, and `.zig` files that no other
/// `.zig` file there imports, which would be a helper of it. A name is listed once.
fn modulesIn(env: Env, folder: []const u8, into: *std.ArrayList([]const u8)) !void {
    var zig: std.StringArrayHashMapUnmanaged([]const u8) = .empty;
    var imported: std.StringHashMapUnmanaged(void) = .empty;
    const first = into.items.len;
    try walk(env, folder, "", into, &zig, &imported);
    next: for (zig.keys(), zig.values()) |path, name| {
        if (imported.contains(path)) continue;
        for (into.items[first..]) |had| if (std.mem.eql(u8, had, name)) continue :next;
        try into.append(env.a, name);
    }
}

/// `zig` is each Zig file and its module name, `imported` the files they import.
fn walk(env: Env, folder: []const u8, prefix: []const u8, into: *std.ArrayList([]const u8), zig: *std.StringArrayHashMapUnmanaged([]const u8), imported: *std.StringHashMapUnmanaged(void)) !void {
    var dir = Io.Dir.cwd().openDir(env.io, folder, .{ .iterate = true }) catch |e| {
        try env.say("cannot read the folder {s}: {s}\n", .{ folder, @errorName(e) });
        return error.Reported;
    };
    defer dir.close(env.io);
    var it = dir.iterate();
    while (try it.next(env.io)) |entry| {
        if (entry.name[0] == '.') continue;
        const path = try std.fs.path.join(env.a, &.{ folder, entry.name });
        if (entry.kind == .directory) {
            try walk(env, path, try std.fmt.allocPrint(env.a, "{s}{s}.", .{ prefix, entry.name }), into, zig, imported);
        } else if (std.mem.endsWith(u8, entry.name, ".pstc")) {
            const stem = entry.name[0 .. entry.name.len - ".pstc".len];
            try into.append(env.a, try std.fmt.allocPrint(env.a, "{s}{s}", .{ prefix, stem }));
        } else if (std.mem.endsWith(u8, entry.name, ".zig")) {
            const stem = entry.name[0 .. entry.name.len - ".zig".len];
            try zig.put(env.a, path, try std.fmt.allocPrint(env.a, "{s}{s}", .{ prefix, stem }));
            var rest: []const u8 = try Io.Dir.cwd().readFileAlloc(env.io, path, env.a, .limited(16 << 20));
            while (std.mem.indexOf(u8, rest, "@import(\"")) |i| {
                rest = rest[i + "@import(\"".len ..];
                const end = std.mem.indexOfScalar(u8, rest, '"') orelse break;
                try imported.put(env.a, try std.fs.path.resolvePosix(env.a, &.{ folder, rest[0..end] }), {});
            }
        }
    }
}

fn lessThan(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.lessThan(u8, x, y);
}

/// Load every module of the project. Loading compiles and type-checks; what a module
/// does outside its words runs, `main` is not called. Returns how many failed.
fn loadAll(env: Env, p: Project, vm: *Vm, total: *usize) !usize {
    var failed: usize = try clashes(env, vm.search);
    var names: std.ArrayList([]const u8) = .empty;
    for (p.source) |folder| try modulesIn(env, folder, &names);
    std.mem.sort([]const u8, names.items, {}, lessThan);
    total.* = names.items.len;
    for (names.items) |name| {
        // a dot would be taken for a folder, and the word would not be found
        const line = try std.fmt.allocPrint(env.a, "use: {s}", .{name});
        // each by itself: what one exports is not set against the next
        const before = try vm.saveVocabs();
        defer vm.restoreVocabs(before);
        if (!pastiche.run(vm, line, "error")) {
            if (vm.quit) return failed + 1;
            failed += 1;
        }
    }
    if (pastiche.background_failures.load(.monotonic) > 0) failed += 1;
    return failed;
}

pub fn check(env: Env) !u8 {
    const p = try required(env);
    const m = try Machine.create(env);
    defer m.destroy();
    m.vm.search = try searchPath(env, p, .verify);
    var total: usize = 0;
    const failed = try loadAll(env, p, &m.vm, &total);
    if (failed > 0) {
        try env.say("check failed: {d} problems in {d} modules\n", .{ failed, total });
        return 1;
    }
    try env.say("{d} modules checked\n", .{total});
    return 0;
}

// ------------------------------------------------------------------- fmt --

/// Every .pstc file at or under `folder`.
fn filesIn(env: Env, folder: []const u8, into: *std.ArrayList([]const u8)) !void {
    var dir = Io.Dir.cwd().openDir(env.io, folder, .{ .iterate = true }) catch |e| switch (e) {
        error.NotDir => return into.append(env.a, folder),
        else => {
            try env.say("cannot read {s}: {s}\n", .{ folder, @errorName(e) });
            return error.Reported;
        },
    };
    defer dir.close(env.io);
    var it = dir.iterate();
    while (try it.next(env.io)) |entry| {
        if (entry.name[0] == '.') continue;
        const path = try std.fs.path.join(env.a, &.{ folder, entry.name });
        if (entry.kind == .directory) {
            try filesIn(env, path, into);
        } else if (std.mem.endsWith(u8, entry.name, ".pstc")) try into.append(env.a, path);
    }
}

/// `fmt [--check] [file or folder ...]`: without names, the project's sources and tests.
/// With `check` nothing is written and the status says whether all were formatted.
pub fn format(env: Env, named: []const [:0]const u8) !u8 {
    const only_check = named.len > 0 and std.mem.eql(u8, named[0], "--check");
    const given = named[@intFromBool(only_check)..];
    var files: std.ArrayList([]const u8) = .empty;
    for (given) |n| try filesIn(env, n, &files);
    if (given.len == 0) {
        const p = try required(env);
        for (p.source) |folder| try filesIn(env, folder, &files);
        if (exists(env.io, p.tests)) try filesIn(env, p.tests, &files);
    }
    std.mem.sort([]const u8, files.items, {}, lessThan);
    var status: u8 = 0;
    for (files.items) |path| {
        const src = Io.Dir.cwd().readFileAlloc(env.io, path, env.a, .limited(16 << 20)) catch |e| {
            try env.say("cannot read {s}: {s}\n", .{ path, @errorName(e) });
            status = 1;
            continue;
        };
        const set = pastiche.fmt.format(env.a, src) catch |e| {
            try env.say("{s}: not formatted: {s}\n", .{ path, @errorName(e) });
            status = 1;
            continue;
        };
        if (std.mem.eql(u8, set, src)) continue;
        try env.say("{s}\n", .{path});
        if (only_check) status = 1 else try Io.Dir.cwd().writeFile(env.io, .{ .sub_path = path, .data = set });
    }
    return status;
}

// ----------------------------------------------------------------- build --

/// The end of a built program: the length of what was added, then this.
const magic = "PSTCBNDL";
/// the entry that is no file but the entry module's name
const main_key = "#main";

pub fn build(env: Env) !u8 {
    const p = try required(env);
    const m = try Machine.create(env);
    defer m.destroy();
    var found: pastiche.Found = .{ .a = env.a };
    m.vm.search = try searchPath(env, p, .pinned);
    m.vm.found = &found;
    var total: usize = 0;
    if (try loadAll(env, p, &m.vm, &total) > 0) {
        try env.say("not built\n", .{});
        return 1;
    }
    const word = try std.fmt.allocPrint(env.a, "{s}/main", .{p.main});
    if (m.vm.lookup(word) == null) {
        try env.say("module {s} has no word `main`; not built\n", .{p.main});
        return 1;
    }
    var payload: std.ArrayList(u8) = .empty;
    try add(env.a, &payload, main_key, p.main);
    var it = found.files.iterator();
    while (it.next()) |e| try add(env.a, &payload, e.key_ptr.*, e.value_ptr.*);

    const self = try Io.Dir.cwd().readFileAlloc(env.io, "/proc/self/exe", env.a, .limited(256 << 20));
    var image: std.ArrayList(u8) = .empty;
    try image.appendSlice(env.a, self[0 .. self.len - payloadSize(self)]);
    try image.appendSlice(env.a, payload.items);
    var len: [8]u8 = undefined;
    std.mem.writeInt(u64, &len, payload.items.len, .little);
    try image.appendSlice(env.a, &len);
    try image.appendSlice(env.a, magic);

    const folder = try std.fs.path.join(env.a, &.{ p.root, "build" });
    try Io.Dir.cwd().createDirPath(env.io, folder);
    const path = try std.fs.path.join(env.a, &.{ folder, p.name });
    // a program that is running cannot be written over, only replaced
    Io.Dir.cwd().deleteFile(env.io, path) catch {};
    try Io.Dir.cwd().writeFile(env.io, .{ .sub_path = path, .data = image.items });
    if (std.c.chmod(try env.a.dupeZ(u8, path), 0o755) != 0) return error.CannotMakeExecutable;
    try env.say("built {s} ({s}), {d} files\n", .{ path, p.version, found.files.count() });
    return 0;
}

fn add(a: std.mem.Allocator, into: *std.ArrayList(u8), name: []const u8, src: []const u8) !void {
    try into.print(a, "{d} {d}\n", .{ name.len, src.len });
    try into.appendSlice(a, name);
    try into.appendSlice(a, src);
}

/// How many bytes at the end of a program were added by `build`.
fn payloadSize(image: []const u8) usize {
    if (image.len < 16 or !std.mem.eql(u8, image[image.len - 8 ..], magic)) return 0;
    const len = std.mem.readInt(u64, image[image.len - 16 ..][0..8], .little);
    return if (len > image.len - 16) 0 else @as(usize, @intCast(len)) + 16;
}

pub const Bundle = struct {
    main: []const u8,
    files: std.StringHashMapUnmanaged([]const u8),
};

/// What this program carries, if it was built from a project.
pub fn bundled(env: Env) !?Bundle {
    const file = Io.Dir.cwd().openFile(env.io, "/proc/self/exe", .{}) catch return null;
    defer file.close(env.io);
    const size = try file.length(env.io);
    if (size < 16) return null;
    var tail: [16]u8 = undefined;
    _ = try file.readPositionalAll(env.io, &tail, size - 16);
    if (!std.mem.eql(u8, tail[8..], magic)) return null;
    const len = std.mem.readInt(u64, tail[0..8], .little);
    if (len > size - 16) return null;
    const payload = try env.a.alloc(u8, @intCast(len));
    _ = try file.readPositionalAll(env.io, payload, size - 16 - len);

    var out: Bundle = .{ .main = "", .files = .empty };
    var rest: []const u8 = payload;
    while (rest.len > 0) {
        const eol = std.mem.indexOfScalar(u8, rest, '\n') orelse return error.DamagedProgram;
        var nums = std.mem.splitScalar(u8, rest[0..eol], ' ');
        const name_len = try std.fmt.parseInt(usize, nums.first(), 10);
        const src_len = try std.fmt.parseInt(usize, nums.rest(), 10);
        rest = rest[eol + 1 ..];
        if (name_len > rest.len or src_len > rest.len - name_len) return error.DamagedProgram;
        const name = rest[0..name_len];
        const src = rest[name_len..][0..src_len];
        if (std.mem.eql(u8, name, main_key)) out.main = src else try out.files.put(env.a, name, src);
        rest = rest[name_len + src_len ..];
    }
    return out;
}

/// Run a built program: every argument is its own.
pub fn runBundled(env: Env, bundle: *const Bundle, args: []const []const u8) !u8 {
    const m = try Machine.create(env);
    defer m.destroy();
    m.vm.bundle = &bundle.files;
    m.vm.args = args;
    return start(env, &m.vm, bundle.main);
}
