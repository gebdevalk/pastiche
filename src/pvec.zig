//! A persistent vector, as Clojure's: a tree with 32 slots a node, and the last items
//! in a `tail` outside it. An update copies the nodes on the way to what changes and
//! shares all the others, so every earlier version stays as it was.
//!
//! `skip` hides items at the front and shares everything with the version it came from,
//! as Clojure's `subvec` does. Once more is hidden than shown, what is left is copied, so
//! that a vector used as a queue does not grow without end.
//!
//! Nothing is freed here: versions share nodes. The allocator is an arena, or the VM's
//! heap, whose collector finds the nodes no version holds any more.
const std = @import("std");
const Allocator = std.mem.Allocator;

const bits = 5;
pub const width = 1 << bits;
const mask = width - 1;

pub fn PVec(comptime T: type) type {
    return struct {
        len: usize = 0,
        /// items of the storage before the first one shown
        start: usize = 0,
        /// bits of the index used below the root
        shift: u6 = bits,
        /// all but the tail, in full leaves; null while everything is in the tail
        root: ?*const Branch = null,
        tail: []const T = &.{},
        /// How much of the tail's block is written. The block has room for a whole
        /// leaf; a version whose tail ends where the writing does may add to it, as
        /// no other version sees past its own length.
        used: ?*usize = null,

        const Self = @This();
        const Leaf = [width]T;
        /// branches, or at the lowest level (shift 5) leaves; filled from the left
        const Branch = [width]?*const anyopaque;

        pub const empty: Self = .{};

        fn tailStart(v: Self) usize {
            return v.start + v.len - v.tail.len;
        }

        fn branch(p: ?*const anyopaque) *const Branch {
            return @ptrCast(@alignCast(p.?));
        }
        fn leaf(p: ?*const anyopaque) *const Leaf {
            return @ptrCast(@alignCast(p.?));
        }

        /// the leaf of the tree that holds item `i`
        fn leafFor(v: Self, i: usize) *const Leaf {
            var node = v.root.?;
            var level = v.shift;
            while (level > bits) : (level -= bits) node = branch(node[(i >> level) & mask]);
            return leaf(node[(i >> bits) & mask]);
        }

        pub fn get(v: Self, i: usize) T {
            std.debug.assert(i < v.len);
            const j = v.start + i;
            const in_tail = v.tailStart();
            return if (j >= in_tail) v.tail[j - in_tail] else v.leafFor(j)[j & mask];
        }

        /// where item `i` is
        pub fn ptrTo(v: *const Self, i: usize) *const T {
            std.debug.assert(i < v.len);
            const j = v.start + i;
            const in_tail = v.tailStart();
            return if (j >= in_tail) &v.tail[j - in_tail] else &v.leafFor(j)[j & mask];
        }

        /// A version without the first `n` items, or empty if there are no more.
        pub fn skip(v: Self, a: Allocator, n: usize) Allocator.Error!Self {
            if (n >= v.len) return empty;
            var out = v;
            out.start += n;
            out.len -= n;
            if (out.start <= out.len + width) return out;
            const items = try a.alloc(T, out.len);
            defer a.free(items);
            out.copyTo(items);
            return fromSlice(a, items);
        }

        /// A version with `x` added at the end.
        pub fn push(v: Self, a: Allocator, x: T) Allocator.Error!Self {
            var out = v;
            if (v.tail.len == width) try out.sinkTail(a);
            const n = out.tail.len;
            if (out.used != null and out.used.?.* == n and n > 0) {
                const block: *Leaf = @ptrCast(@constCast(out.tail.ptr));
                block[n] = x;
                out.used.?.* = n + 1;
                out.tail = block[0 .. n + 1];
            } else {
                try out.newTail(a, out.tail);
                const block: *Leaf = @ptrCast(@constCast(out.tail.ptr));
                block[n] = x;
                out.used.?.* = n + 1;
                out.tail = block[0 .. n + 1];
            }
            out.len += 1;
            return out;
        }

        /// Hang the full tail in the tree as its next leaf. The tail is left empty.
        fn sinkTail(v: *Self, a: Allocator) Allocator.Error!void {
            const at = v.tailStart();
            // a tail is never written to, so it serves as the leaf
            const new: *const Leaf = v.tail[0..width];
            if (v.root) |root| {
                if (at >> bits >= @as(usize, 1) << v.shift) {
                    // the tree is full: one level more
                    const top = try emptyBranch(a);
                    top[0] = root;
                    top[1] = try path(a, v.shift, new);
                    v.root = top;
                    v.shift += bits;
                } else v.root = try hang(a, v.shift, root, at, new);
            } else {
                const root = try emptyBranch(a);
                root[0] = new;
                v.root = root;
            }
            v.tail = &.{};
            v.used = null;
        }

        /// a block of its own for the tail, holding `items`
        fn newTail(v: *Self, a: Allocator, items: []const T) Allocator.Error!void {
            const block = try a.create(Leaf);
            @memcpy(block[0..items.len], items);
            const used = try a.create(usize);
            used.* = items.len;
            v.tail = block[0..items.len];
            v.used = used;
        }

        fn emptyBranch(a: Allocator) Allocator.Error!*Branch {
            const b = try a.create(Branch);
            b.* = @splat(null);
            return b;
        }

        fn copyBranch(a: Allocator, from: *const Branch) Allocator.Error!*Branch {
            const b = try a.create(Branch);
            b.* = from.*;
            return b;
        }

        /// a chain of new branches down to `new`
        fn path(a: Allocator, level: u6, new: *const Leaf) Allocator.Error!*const anyopaque {
            const b = try emptyBranch(a);
            b[0] = if (level == bits) @as(*const anyopaque, new) else try path(a, level - bits, new);
            return b;
        }

        fn hang(a: Allocator, level: u6, node: *const Branch, at: usize, new: *const Leaf) Allocator.Error!*const Branch {
            const out = try copyBranch(a, node);
            const i = (at >> level) & mask;
            out[i] = if (level == bits)
                @as(*const anyopaque, new)
            else if (node[i]) |child|
                try hang(a, level - bits, branch(child), at, new)
            else
                try path(a, level - bits, new);
            return out;
        }

        /// A version with item `i` replaced by `x`.
        pub fn set(v: Self, a: Allocator, i: usize, x: T) Allocator.Error!Self {
            std.debug.assert(i < v.len);
            var out = v;
            const j = v.start + i;
            const in_tail = v.tailStart();
            if (j >= in_tail) {
                try out.newTail(a, v.tail);
                @constCast(out.tail)[j - in_tail] = x;
            } else out.root = branch(try setIn(a, v.shift, v.root.?, j, x));
            return out;
        }

        fn setIn(a: Allocator, level: u6, node: *const anyopaque, i: usize, x: T) Allocator.Error!*const anyopaque {
            if (level == 0) {
                const out = try a.create(Leaf);
                out.* = leaf(node).*;
                out[i & mask] = x;
                return out;
            }
            const out = try copyBranch(a, branch(node));
            const at = (i >> level) & mask;
            out[at] = try setIn(a, level - bits, out[at].?, i, x);
            return out;
        }

        /// A version without the last item. The vector must not be empty.
        pub fn pop(v: Self, a: Allocator) Allocator.Error!Self {
            std.debug.assert(v.len > 0);
            if (v.len == 1) return empty;
            var out = v;
            out.len -= 1;
            if (v.tail.len > 1) {
                out.tail = v.tail[0 .. v.tail.len - 1];
                return out;
            }
            // the tree's last leaf becomes the tail
            const at = v.tailStart() - width;
            // a full leaf of the tree: never added to in place
            out.tail = v.leafFor(at);
            out.used = null;
            out.root = try unhang(a, v.shift, v.root.?, at);
            if (out.root) |root| {
                if (out.shift > bits and root[1] == null) {
                    out.root = branch(root[0]);
                    out.shift -= bits;
                }
            } else out.shift = bits;
            return out;
        }

        /// the tree without its last leaf, which starts at `at`; null if nothing is left
        fn unhang(a: Allocator, level: u6, node: *const Branch, at: usize) Allocator.Error!?*const Branch {
            const i = (at >> level) & mask;
            const child: ?*const Branch = if (level == bits) null else try unhang(a, level - bits, branch(node[i]), at);
            if (child == null and i == 0) return null;
            const out = try copyBranch(a, node);
            out[i] = child;
            return out;
        }

        /// A vector of `items`, built a leaf at a time.
        pub fn fromSlice(a: Allocator, items: []const T) Allocator.Error!Self {
            var v: Self = empty;
            var i: usize = 0;
            while (i < items.len) {
                if (v.tail.len == width) try v.sinkTail(a);
                const n = @min(width, items.len - i);
                try v.newTail(a, items[i..][0..n]);
                v.len += n;
                i += n;
            }
            return v;
        }

        /// A vector of the `n` items `source.at` gives.
        pub fn build(a: Allocator, n: usize, source: anytype) Allocator.Error!Self {
            var v: Self = empty;
            while (v.len < n) {
                if (v.tail.len == width) try v.sinkTail(a);
                try v.newTail(a, &.{});
                const here = @min(width, n - v.len);
                const block: *Leaf = @ptrCast(@constCast(v.tail.ptr));
                for (block[0..here], v.len..) |*x, i| x.* = source.at(i);
                v.tail = block[0..here];
                v.used.?.* = here;
                v.len += here;
            }
            return v;
        }

        /// Copy the items to `out`, which has room for exactly `len` of them.
        pub fn copyTo(v: Self, out: []T) void {
            std.debug.assert(out.len == v.len);
            const end = v.start + v.len;
            const in_tail = v.tailStart();
            var i = v.start;
            while (i < @min(in_tail, end)) {
                const off = i & mask;
                const n = @min(width - off, @min(in_tail, end) - i);
                @memcpy(out[i - v.start ..][0..n], v.leafFor(i)[off..][0..n]);
                i += n;
            }
            if (end > in_tail) {
                const from = @max(in_tail, v.start);
                @memcpy(out[from - v.start ..], v.tail[from - in_tail .. end - in_tail]);
            }
        }
    };
}

const Ints = PVec(u32);

fn expectItems(v: Ints, want: []const u32) !void {
    try std.testing.expectEqual(want.len, v.len);
    for (want, 0..) |x, i| try std.testing.expectEqual(x, v.get(i));
    const got = try std.testing.allocator.alloc(u32, v.len);
    defer std.testing.allocator.free(got);
    v.copyTo(got);
    try std.testing.expectEqualSlices(u32, want, got);
}

test "push, set and pop through three levels of tree" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // past 32 * 32 * 32 + 32 the tree is three branches deep
    const n = width * width * width + 3 * width + 7;
    const want = try a.alloc(u32, n);
    for (want, 0..) |*x, i| x.* = @intCast(i);

    var v: Ints = .empty;
    for (want) |x| v = try v.push(a, x);
    try expectItems(v, want);
    try std.testing.expectEqual(@as(u6, 3 * bits), v.shift);
    try expectItems(try Ints.fromSlice(a, want), want);

    var i: usize = n;
    while (i > 0) {
        i -= 1;
        v = try v.pop(a);
        if (i % 997 == 0 or i < 2 * width + 2 or (i > 1020 and i < 1100)) try expectItems(v, want[0..i]);
    }
}

test "earlier versions do not change" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng: std.Random.DefaultPrng = .init(1);
    const r = prng.random();

    var model: std.ArrayList(u32) = .empty;
    var v: Ints = .empty;
    var kept: std.ArrayList(struct { Ints, []const u32 }) = .empty;
    for (0..20_000) |step| {
        switch (r.uintLessThan(u8, 10)) {
            0...5 => {
                const x = r.int(u32);
                try model.append(a, x);
                v = try v.push(a, x);
            },
            6, 7 => if (model.items.len > 0) {
                const i = r.uintLessThan(usize, model.items.len);
                const x = r.int(u32);
                model.items[i] = x;
                v = try v.set(a, i, x);
            },
            else => if (model.items.len > 0) {
                _ = model.pop();
                v = try v.pop(a);
            },
        }
        if (step % 500 == 0) try kept.append(a, .{ v, try a.dupe(u32, model.items) });
    }
    try expectItems(v, model.items);
    for (kept.items) |k| try expectItems(k[0], k[1]);
}

test "skipping from the front, then changing what is left" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng: std.Random.DefaultPrng = .init(2);
    const r = prng.random();

    var model: std.ArrayList(u32) = .empty;
    var v: Ints = .empty;
    for (0..40_000) |step| {
        switch (r.uintLessThan(u8, 12)) {
            0...6 => {
                const x = r.int(u32);
                try model.append(a, x);
                v = try v.push(a, x);
            },
            7 => if (model.items.len > 0) {
                const i = r.uintLessThan(usize, model.items.len);
                const x = r.int(u32);
                model.items[i] = x;
                v = try v.set(a, i, x);
            },
            8 => if (model.items.len > 0) {
                _ = model.pop();
                v = try v.pop(a);
            },
            else => {
                const n = r.uintLessThan(usize, if (step % 97 == 0) 2000 else 6);
                const gone = @min(n, model.items.len);
                std.mem.copyForwards(u32, model.items, model.items[gone..]);
                model.items.len -= gone;
                v = try v.skip(a, n);
            },
        }
        // what is hidden stays in proportion to what is shown
        try std.testing.expect(v.start <= v.len + width + 1);
        if (step % 501 == 0) try expectItems(v, model.items);
    }
    try expectItems(v, model.items);
}

test "two versions that add to the same one stay apart" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try Ints.fromSlice(a, &.{ 1, 2 });
    const x = try base.push(a, 3);
    const y = try base.push(a, 4);
    const z = try (try x.pop(a)).push(a, 5);
    try expectItems(base, &.{ 1, 2 });
    try expectItems(x, &.{ 1, 2, 3 });
    try expectItems(y, &.{ 1, 2, 4 });
    try expectItems(z, &.{ 1, 2, 5 });
}
