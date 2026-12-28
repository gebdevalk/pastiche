//! A map that native code keeps for itself: one whose earlier versions nobody can see, so
//! that putting something in it changes it where it is. When it leaves the word it was
//! made in, it becomes a persistent map (pmap.zig) with the same entries, put there in the
//! same order.
//!
//! The entries are in the order they first came, with beside them an index: a hash table
//! of their numbers. All of it is on the heap, where the collector finds what it refers to.
const std = @import("std");
const Allocator = std.mem.Allocator;

/// `Context` gives `hash(i64) u64`, of which the high bits count, and `eql(i64, i64) bool`.
pub const Table = extern struct {
    count: usize,
    entries: [*]Entry,
    /// one more than the number of an entry, or 0
    index: [*]u32,
    /// the index has 2^bits places, and there is room for half as many entries
    bits: usize,

    pub const Entry = extern struct { key: i64, value: i64 };
    const first_bits = 4;

    pub fn init(t: *Table, a: Allocator) Allocator.Error!void {
        try t.room(a, first_bits);
        t.count = 0;
    }

    fn room(t: *Table, a: Allocator, bits: usize) Allocator.Error!void {
        const size = @as(usize, 1) << @intCast(bits);
        const entries = try a.alloc(Entry, size / 2);
        const index = try a.alloc(u32, size);
        @memset(index, 0);
        t.entries = entries.ptr;
        t.index = index.ptr;
        t.bits = bits;
    }

    /// where in the index `key` is, or where it would go
    inline fn find(t: *const Table, comptime Context: type, key: i64) *u32 {
        const last = (@as(usize, 1) << @intCast(t.bits)) - 1;
        var at: usize = @intCast(Context.hash(key) >> @intCast(64 - t.bits));
        while (t.index[at] != 0) : (at = (at + 1) & last) {
            if (Context.eql(t.entries[t.index[at] - 1].key, key)) break;
        }
        return &t.index[at];
    }

    pub inline fn get(t: *const Table, comptime Context: type, key: i64) ?i64 {
        const n = t.find(Context, key).*;
        return if (n == 0) null else t.entries[n - 1].value;
    }

    pub inline fn put(t: *Table, comptime Context: type, a: Allocator, key: i64, x: i64) Allocator.Error!void {
        var place = t.find(Context, key);
        if (place.* != 0) {
            t.entries[place.* - 1].value = x;
            return;
        }
        if (t.count == @as(usize, 1) << @intCast(t.bits - 1)) {
            try t.grow(Context, a);
            place = t.find(Context, key);
        }
        t.entries[t.count] = .{ .key = key, .value = x };
        t.count += 1;
        place.* = @intCast(t.count);
    }

    noinline fn grow(t: *Table, comptime Context: type, a: Allocator) Allocator.Error!void {
        if (t.bits == 32) return error.OutOfMemory;
        const old = t.entries[0..t.count];
        try t.room(a, t.bits + 1);
        @memcpy(t.entries[0..old.len], old);
        for (old, 1..) |e, n| t.find(Context, e.key).* = @intCast(n);
    }
};

const Plain = struct {
    pub fn hash(k: i64) u64 {
        // on purpose, only a few different ones
        return @as(u64, @bitCast(k)) % 5 << 60;
    }
    pub fn eql(a: i64, b: i64) bool {
        return a == b;
    }
};

test "a table against a model, with hashes that collide" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var t: Table = undefined;
    try t.init(a);
    var model: std.AutoArrayHashMapUnmanaged(i64, i64) = .empty;
    var random: std.Random.DefaultPrng = .init(1);
    for (0..2000) |i| {
        const k = random.random().intRangeAtMost(i64, -300, 300);
        try t.put(Plain, a, k, @intCast(i));
        try model.put(a, k, @intCast(i));
    }
    try std.testing.expectEqual(model.count(), t.count);
    for (model.keys(), model.values(), t.entries[0..t.count]) |k, v, e| {
        try std.testing.expectEqual(v, t.get(Plain, k).?);
        try std.testing.expectEqual(k, e.key);
    }
    try std.testing.expectEqual(null, t.get(Plain, 301));
}
