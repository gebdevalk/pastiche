//! A persistent sorted map: a balanced tree, each node knowing how many it holds. An update
//! copies the nodes on the way to what changes and shares all the others. The balance is
//! that of Haskell's `Data.Map` (Adams' trees, with 3 and 2).
//!
//! Nothing is freed here, as in pvec.zig: versions share nodes.
//!
//! `Context` gives `order(a, b) !std.math.Order` and its `Error`, which has `OutOfMemory`.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub fn PTree(comptime K: type, comptime V: type, comptime Context: type) type {
    return struct {
        root: ?*const Node = null,

        const Self = @This();
        pub const Error = Context.Error;
        pub const Entry = struct { key: K, value: V };
        const Node = struct { entry: Entry, size: usize, left: ?*const Node, right: ?*const Node };
        const Link = ?*const Node;

        pub const empty: Self = .{};

        fn size(n: Link) usize {
            return if (n) |x| x.size else 0;
        }
        pub fn count(m: Self) usize {
            return size(m.root);
        }

        fn node(a: Allocator, e: Entry, l: Link, r: Link) Error!*const Node {
            const n = try a.create(Node);
            n.* = .{ .entry = e, .size = size(l) + size(r) + 1, .left = l, .right = r };
            return n;
        }

        /// a node of two sides of which one has gained or the other lost one
        fn balance(a: Allocator, e: Entry, l: Link, r: Link) Error!*const Node {
            if (size(l) + size(r) <= 1) return node(a, e, l, r);
            if (size(r) > 3 * size(l)) {
                const x = r.?;
                if (size(x.left) < 2 * size(x.right)) return node(a, x.entry, try node(a, e, l, x.left), x.right);
                const y = x.left.?;
                return node(a, y.entry, try node(a, e, l, y.left), try node(a, x.entry, y.right, x.right));
            }
            if (size(l) > 3 * size(r)) {
                const x = l.?;
                if (size(x.right) < 2 * size(x.left)) return node(a, x.entry, x.left, try node(a, e, x.right, r));
                const y = x.right.?;
                return node(a, y.entry, try node(a, x.entry, x.left, y.left), try node(a, e, y.right, r));
            }
            return node(a, e, l, r);
        }

        /// two sides of any sizes, with `e` between them
        fn join(a: Allocator, e: Entry, l: Link, r: Link) Error!*const Node {
            if (l != null and r != null) {
                if (3 * size(l) < size(r)) return balance(a, r.?.entry, try join(a, e, l, r.?.left), r.?.right);
                if (3 * size(r) < size(l)) return balance(a, l.?.entry, l.?.left, try join(a, e, l.?.right, r));
                return node(a, e, l, r);
            }
            if (l) |x| return if (x.right == null) balance(a, x.entry, x.left, try node(a, e, null, null)) else balance(a, x.entry, x.left, try join(a, e, x.right, null));
            if (r) |x| return if (x.left == null) balance(a, x.entry, try node(a, e, null, null), x.right) else balance(a, x.entry, try join(a, e, null, x.left), x.right);
            return node(a, e, null, null);
        }

        pub fn find(m: Self, key: K) Error!?*const Entry {
            var at = m.root;
            while (at) |n| at = switch (try Context.order(key, n.entry.key)) {
                .lt => n.left,
                .gt => n.right,
                .eq => return &n.entry,
            };
            return null;
        }

        pub fn put(m: Self, a: Allocator, key: K, value: V) Error!Self {
            return .{ .root = try putIn(a, m.root, .{ .key = key, .value = value }) };
        }
        fn putIn(a: Allocator, at: Link, e: Entry) Error!*const Node {
            const n = at orelse return node(a, e, null, null);
            return switch (try Context.order(e.key, n.entry.key)) {
                .lt => balance(a, n.entry, try putIn(a, n.left, e), n.right),
                .gt => balance(a, n.entry, n.left, try putIn(a, n.right, e)),
                // the key stays as it was first put in, as in pmap.zig
                .eq => node(a, .{ .key = n.entry.key, .value = e.value }, n.left, n.right),
            };
        }

        pub fn remove(m: Self, a: Allocator, key: K) Error!Self {
            if (try m.find(key) == null) return m;
            return .{ .root = try removeIn(a, m.root.?, key) };
        }
        fn removeIn(a: Allocator, n: *const Node, key: K) Error!Link {
            switch (try Context.order(key, n.entry.key)) {
                .lt => return try balance(a, n.entry, try removeIn(a, n.left.?, key), n.right),
                .gt => return try balance(a, n.entry, n.left, try removeIn(a, n.right.?, key)),
                .eq => {},
            }
            if (n.left == null) return n.right;
            if (n.right == null) return n.left;
            // the nearest one of the larger side takes its place
            if (size(n.left) > size(n.right)) {
                const near = last(n.left.?);
                return try balance(a, near, try withoutLast(a, n.left.?), n.right);
            }
            const near = first(n.right.?);
            return try balance(a, near, n.left, try withoutFirst(a, n.right.?));
        }
        fn first(n: *const Node) Entry {
            var at = n;
            while (at.left) |x| at = x;
            return at.entry;
        }
        fn last(n: *const Node) Entry {
            var at = n;
            while (at.right) |x| at = x;
            return at.entry;
        }
        fn withoutFirst(a: Allocator, n: *const Node) Error!Link {
            const l = n.left orelse return n.right;
            return try balance(a, n.entry, try withoutFirst(a, l), n.right);
        }
        fn withoutLast(a: Allocator, n: *const Node) Error!Link {
            const r = n.right orelse return n.left;
            return try balance(a, n.entry, n.left, try withoutLast(a, r));
        }

        /// those whose key is not below `key`, or with `past` those above it
        pub fn from(m: Self, a: Allocator, key: K, past: bool) Error!Self {
            return .{ .root = try fromIn(a, m.root, key, past) };
        }
        fn fromIn(a: Allocator, at: Link, key: K, past: bool) Error!Link {
            const n = at orelse return null;
            return switch (try Context.order(n.entry.key, key)) {
                .lt => fromIn(a, n.right, key, past),
                .eq => if (past) n.right else try join(a, n.entry, null, n.right),
                .gt => try join(a, n.entry, try fromIn(a, n.left, key, past), n.right),
            };
        }
        /// those whose key is below `key`
        pub fn until(m: Self, a: Allocator, key: K) Error!Self {
            return .{ .root = try untilIn(a, m.root, key) };
        }
        fn untilIn(a: Allocator, at: Link, key: K) Error!Link {
            const n = at orelse return null;
            return switch (try Context.order(n.entry.key, key)) {
                .lt => try join(a, n.entry, n.left, try untilIn(a, n.right, key)),
                .eq => n.left,
                .gt => untilIn(a, n.left, key),
            };
        }

        /// the entry with `i` before it
        pub fn nth(m: Self, index: usize) *const Entry {
            var i = index;
            var n = m.root.?;
            while (true) {
                const before = size(n.left);
                if (i == before) return &n.entry;
                if (i < before) n = n.left.? else {
                    i -= before + 1;
                    n = n.right.?;
                }
            }
        }

        /// all of them, in order
        pub fn copyTo(m: Self, out: []Entry) void {
            var i: usize = 0;
            copyNode(m.root, out, &i);
        }
        fn copyNode(link: Link, out: []Entry, i: *usize) void {
            const n = link orelse return;
            copyNode(n.left, out, i);
            out[i.*] = n.entry;
            i.* += 1;
            copyNode(n.right, out, i);
        }

        /// is every side at most three times the other, and every size right?
        fn sound(link: Link) bool {
            const n = link orelse return true;
            const l = size(n.left);
            const r = size(n.right);
            if (n.size != l + r + 1) return false;
            if (l + r > 1 and (l > 3 * r or r > 3 * l)) return false;
            return sound(n.left) and sound(n.right);
        }
    };
}

test "a sorted tree against an array of what is in it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const M = PTree(u32, u32, struct {
        pub const Error = error{OutOfMemory};
        pub fn order(x: u32, y: u32) Error!std.math.Order {
            return std.math.order(x, y);
        }
    });
    const most = 200;
    var prng: std.Random.DefaultPrng = .init(5);
    const r = prng.random();
    var m: M = .empty;
    var has: [most]?u32 = @splat(null);
    for (0..6000) |step| {
        const k = r.uintLessThan(u32, most);
        const old = m;
        const was = has[k];
        // grow, then shrink, and so on
        if (r.uintLessThan(u32, 10) < @as(u32, if (step / 1000 % 2 == 0) 7 else 3)) {
            m = try m.put(a, k, @intCast(step));
            has[k] = @intCast(step);
        } else {
            m = try m.remove(a, k);
            has[k] = null;
        }
        try std.testing.expect(M.sound(m.root));
        try std.testing.expectEqual(was, if (try old.find(k)) |e| e.value else null);
        if (step % 50 != 0) continue;
        var i: usize = 0;
        for (has, 0..) |v, key| {
            try std.testing.expectEqual(v, if (try m.find(@intCast(key))) |e| e.value else null);
            if (v == null) continue;
            try std.testing.expectEqual(@as(u32, @intCast(key)), m.nth(i).key);
            i += 1;
        }
        try std.testing.expectEqual(i, m.count());
        const upper = try m.from(a, k, false);
        const above = try m.from(a, k, true);
        const lower = try m.until(a, k);
        for ([_]M{ upper, above, lower }) |part| try std.testing.expect(M.sound(part.root));
        try std.testing.expectEqual(m.count(), upper.count() + lower.count());
        try std.testing.expectEqual(upper.count(), above.count() + @intFromBool(has[k] != null));
        for (0..upper.count()) |j| try std.testing.expect(upper.nth(j).key >= k);
        for (0..lower.count()) |j| try std.testing.expect(lower.nth(j).key < k);
    }
}
