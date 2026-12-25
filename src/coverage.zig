//! Word coverage, for `zig build coverage`: which words ran. Counting is
//! compiled in only with `-Dcoverage` (the `coverage` build step sets it), so
//! an ordinary build pays nothing. Counters are global, so a report covers
//! every VM a test run made.
const std = @import("std");
const Io = std.Io;
const options = @import("build_options");

pub const enabled: bool = options.coverage;

/// What a `Word` holds: a pointer to its counter, or nothing.
pub const Hits = if (enabled) *u64 else void;

const alloc = std.heap.page_allocator;
var counters: std.StringArrayHashMapUnmanaged(*u64) = .empty;

/// threads make words too
var mutex: std.c.pthread_mutex_t = .{};
/// how many counters, the first ones made, are of the library's words
var library: ?usize = null;

extern "c" fn atexit(run: *const fn () callconv(.c) void) c_int;

/// Called when the prelude is in: the words so far are the library, and those made later
/// are a program's own. The report is printed as the program ends, after every test.
pub fn seal() void {
    _ = std.c.pthread_mutex_lock(&mutex);
    defer _ = std.c.pthread_mutex_unlock(&mutex);
    if (library != null) return;
    library = counters.count();
    _ = atexit(atEnd);
}

fn atEnd() callconv(.c) void {
    var aw: Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    report(&aw.writer, &.{ "kernel", "math" }) catch return;
    std.debug.print("\n{s}", .{aw.written()});
}

/// The counter of `vocab:name`, made on first use.
pub fn counter(vocab: []const u8, name: []const u8) std.mem.Allocator.Error!*u64 {
    _ = std.c.pthread_mutex_lock(&mutex);
    defer _ = std.c.pthread_mutex_unlock(&mutex);
    const key = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ vocab, name });
    const entry = try counters.getOrPut(alloc, key);
    if (entry.found_existing) {
        alloc.free(key);
    } else {
        entry.value_ptr.* = try alloc.create(u64);
        entry.value_ptr.*.* = 0;
    }
    return entry.value_ptr.*;
}

/// The words of the libraries that never ran, by vocabulary, and the totals.
pub fn report(w: *Io.Writer, vocabs: []const []const u8) Io.Writer.Error!void {
    if (!enabled) return w.writeAll("coverage was not compiled in (zig build coverage)\n");
    var total: usize = 0;
    var ran: usize = 0;
    for (vocabs) |v| {
        var missed: std.ArrayList([]const u8) = .empty;
        defer missed.deinit(alloc);
        var n: usize = 0;
        var hit: usize = 0;
        const count = library orelse counters.count();
        for (counters.keys()[0..count], counters.values()[0..count]) |key, hits| {
            if (!std.mem.startsWith(u8, key, v) or key.len <= v.len or key[v.len] != '/') continue;
            n += 1;
            if (hits.* > 0) hit += 1 else missed.append(alloc, key[v.len + 1 ..]) catch {};
        }
        std.mem.sort([]const u8, missed.items, {}, struct {
            fn less(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.less);
        try w.print("{s}: {d} of {d} words ran\n", .{ v, hit, n });
        if (missed.items.len > 0) {
            try w.writeAll("  never ran:");
            for (missed.items) |m| try w.print(" {s}", .{m});
            try w.writeByte('\n');
        }
        total += n;
        ran += hit;
    }
    try w.print("total: {d} of {d} words ran\n", .{ ran, total });
}
