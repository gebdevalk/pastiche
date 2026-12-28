//! A persistent list: adding at the front, and leaving out the first, take no longer for a
//! long one and share all the others. It is Okasaki's random-access list: a chain of full
//! trees whose sizes grow, so an item is also found by its index without walking there.
//!
//! Nothing is freed here, as in pvec.zig: versions share nodes.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub fn PList(comptime T: type) type {
    return struct {
        len: usize = 0,
        head: ?*const Link = null,

        const Self = @This();

        /// the first item, then those of `left`, then those of `right`
        const Tree = struct { item: T, left: ?*const Tree = null, right: ?*const Tree = null };
        const Link = struct { size: usize, tree: *const Tree, next: ?*const Link };

        pub const empty: Self = .{};

        fn link(a: Allocator, size: usize, tree: *const Tree, next: ?*const Link) Allocator.Error!*const Link {
            const l = try a.create(Link);
            l.* = .{ .size = size, .tree = tree, .next = next };
            return l;
        }

        /// with `x` before the first
        pub fn push(v: Self, a: Allocator, x: T) Allocator.Error!Self {
            const t = try a.create(Tree);
            if (v.head) |one| if (one.next) |two| if (one.size == two.size) {
                t.* = .{ .item = x, .left = one.tree, .right = two.tree };
                return .{ .len = v.len + 1, .head = try link(a, 1 + 2 * one.size, t, two.next) };
            };
            t.* = .{ .item = x };
            return .{ .len = v.len + 1, .head = try link(a, 1, t, v.head) };
        }

        /// without the first `n`, or empty if there are no more
        pub fn skip(v: Self, a: Allocator, n: usize) Allocator.Error!Self {
            if (n >= v.len) return .empty;
            var left = n;
            var head = v.head;
            while (left > 0) {
                const l = head.?;
                if (left >= l.size) {
                    left -= l.size;
                    head = l.next;
                    continue;
                }
                const half = (l.size - 1) / 2;
                head = try link(a, half, l.tree.left.?, try link(a, half, l.tree.right.?, l.next));
                left -= 1;
            }
            return .{ .len = v.len - n, .head = head };
        }

        pub fn get(v: Self, at: usize) T {
            var i = at;
            var l = v.head.?;
            while (i >= l.size) {
                i -= l.size;
                l = l.next.?;
            }
            var size = l.size;
            var t = l.tree;
            while (i > 0) {
                size = (size - 1) / 2;
                i -= 1;
                if (i < size) t = t.left.? else {
                    i -= size;
                    t = t.right.?;
                }
            }
            return t.item;
        }

        pub fn set(v: Self, a: Allocator, i: usize, x: T) Allocator.Error!Self {
            return .{ .len = v.len, .head = try setLink(a, v.head.?, i, x) };
        }
        fn setLink(a: Allocator, l: *const Link, i: usize, x: T) Allocator.Error!*const Link {
            if (i >= l.size) return link(a, l.size, l.tree, try setLink(a, l.next.?, i - l.size, x));
            return link(a, l.size, try setTree(a, l.tree, l.size, i, x), l.next);
        }
        fn setTree(a: Allocator, t: *const Tree, size: usize, i: usize, x: T) Allocator.Error!*const Tree {
            const n = try a.create(Tree);
            n.* = t.*;
            const half = (size - 1) / 2;
            if (i == 0) n.item = x else if (i - 1 < half)
                n.left = try setTree(a, t.left.?, half, i - 1, x)
            else
                n.right = try setTree(a, t.right.?, half, i - 1 - half, x);
            return n;
        }

        /// `items` in front of those of `v`
        pub fn before(v: Self, a: Allocator, items: []const T) Allocator.Error!Self {
            var out = v;
            var i = items.len;
            while (i > 0) {
                i -= 1;
                out = try out.push(a, items[i]);
            }
            return out;
        }

        pub fn copyTo(v: Self, out: []T) void {
            var at: usize = 0;
            var l = v.head;
            while (l) |x| : (l = x.next) copyTree(x.tree, out, &at);
        }
        fn copyTree(t: *const Tree, out: []T, at: *usize) void {
            out[at.*] = t.item;
            at.* += 1;
            if (t.left) |x| copyTree(x, out, at);
            if (t.right) |x| copyTree(x, out, at);
        }
    };
}

test "a list against an array, and old versions stay" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const L = PList(usize);
    var v: L = .empty;
    var versions: [300]L = undefined;
    for (&versions, 0..) |*old, n| {
        old.* = v;
        v = try v.push(a, n);
    }
    for (versions, 0..) |old, n| {
        try std.testing.expectEqual(n, old.len);
        for (0..n) |i| try std.testing.expectEqual(n - 1 - i, old.get(i));
        for ([_]usize{ 0, 1, 2, n / 2, n -| 1, n, n + 1 }) |k| {
            const s = try old.skip(a, k);
            try std.testing.expectEqual(n -| k, s.len);
            for (0..s.len) |i| try std.testing.expectEqual(n - 1 - k - i, s.get(i));
        }
        var out: [300]usize = undefined;
        old.copyTo(out[0..n]);
        for (0..n) |i| try std.testing.expectEqual(old.get(i), out[i]);
    }
    const w = versions[200];
    for (0..200) |i| {
        const c = try w.set(a, i, 7777);
        for (0..200) |j| try std.testing.expectEqual(if (i == j) 7777 else w.get(j), c.get(j));
    }
}
