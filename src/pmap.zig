//! A persistent hash map: a hash array mapped trie (the compact CHAMP layout). A node
//! takes five bits of the hash; it holds the entries that are alone at their place and
//! the nodes below the places that are shared. An update copies the nodes on the way to
//! what changes and shares all the others. Entries are in no particular order.
//!
//! Nothing is freed here, as in pvec.zig: versions share nodes.
//!
//! `Context` gives `hash(key) u32` and `eql(a, b) bool`, and may give `mark(key, value) u16`:
//! bits that say what was put in, kept together in `marks`.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub fn PMap(comptime K: type, comptime V: type, comptime Context: type) type {
    return struct {
        count: usize = 0,
        root: ?*const Node = null,
        /// the marks of every entry there is, and of those there were
        marks: u16 = 0,

        const Self = @This();

        pub const Entry = struct { hash: u32, key: K, value: V };

        const Node = struct {
            /// which of the 32 places hold an entry, and which a node
            datamap: u32 = 0,
            nodemap: u32 = 0,
            /// in the order of their places; below the last level of the hash, a plain
            /// list of the keys whose hashes are equal
            entries: []const Entry = &.{},
            kids: []const *const Node = &.{},
        };

        pub const empty: Self = .{};

        fn placeOf(hash: u32, shift: u6) u32 {
            return @as(u32, 1) << @truncate(hash >> @intCast(shift));
        }

        /// where `bit` falls among the places set in `map`
        fn indexOf(map: u32, bit: u32) usize {
            return @popCount(map & (bit - 1));
        }

        pub fn get(m: Self, key: K) ?V {
            var node = m.root orelse return null;
            const hash = Context.hash(key);
            var shift: u6 = 0;
            while (shift < 32) : (shift += 5) {
                const bit = placeOf(hash, shift);
                if (node.datamap & bit != 0) {
                    const e = node.entries[indexOf(node.datamap, bit)];
                    return if (Context.eql(e.key, key)) e.value else null;
                }
                if (node.nodemap & bit == 0) return null;
                node = node.kids[indexOf(node.nodemap, bit)];
            }
            for (node.entries) |e| if (Context.eql(e.key, key)) return e.value;
            return null;
        }

        /// A version in which `key` has `value`.
        pub fn put(m: Self, a: Allocator, key: K, value: V) Allocator.Error!Self {
            var added = false;
            const e: Entry = .{ .hash = Context.hash(key), .key = key, .value = value };
            const root = try putIn(a, m.root orelse &Node{}, 0, e, &added);
            const mark = if (@hasDecl(Context, "mark")) Context.mark(key, value) else 0;
            return .{ .root = root, .count = m.count + @intFromBool(added), .marks = m.marks | mark };
        }

        fn make(a: Allocator, node: Node) Allocator.Error!*const Node {
            const n = try a.create(Node);
            n.* = node;
            return n;
        }

        fn inserted(comptime T: type, a: Allocator, from: []const T, i: usize, x: T) Allocator.Error![]const T {
            const out = try a.alloc(T, from.len + 1);
            @memcpy(out[0..i], from[0..i]);
            out[i] = x;
            @memcpy(out[i + 1 ..], from[i..]);
            return out;
        }

        fn replaced(comptime T: type, a: Allocator, from: []const T, i: usize, x: T) Allocator.Error![]const T {
            const out = try a.dupe(T, from);
            out[i] = x;
            return out;
        }

        fn removed(comptime T: type, a: Allocator, from: []const T, i: usize) Allocator.Error![]const T {
            const out = try a.alloc(T, from.len - 1);
            @memcpy(out[0..i], from[0..i]);
            @memcpy(out[i..], from[i + 1 ..]);
            return out;
        }

        /// a node for two keys that share the places above `shift`
        fn pair(a: Allocator, shift: u6, x: Entry, y: Entry) Allocator.Error!*const Node {
            if (shift >= 32) return make(a, .{ .entries = try a.dupe(Entry, &.{ x, y }) });
            const bx = placeOf(x.hash, shift);
            const by = placeOf(y.hash, shift);
            if (bx == by) return make(a, .{
                .nodemap = bx,
                .kids = try a.dupe(*const Node, &.{try pair(a, shift + 5, x, y)}),
            });
            const two: [2]Entry = if (bx < by) .{ x, y } else .{ y, x };
            return make(a, .{ .datamap = bx | by, .entries = try a.dupe(Entry, &two) });
        }

        fn putIn(a: Allocator, node: *const Node, shift: u6, e: Entry, added: *bool) Allocator.Error!*const Node {
            var out = node.*;
            if (shift >= 32) {
                for (node.entries, 0..) |x, i| if (Context.eql(x.key, e.key)) {
                    out.entries = try replaced(Entry, a, node.entries, i, e);
                    return make(a, out);
                };
                added.* = true;
                out.entries = try inserted(Entry, a, node.entries, node.entries.len, e);
                return make(a, out);
            }
            const bit = placeOf(e.hash, shift);
            if (node.datamap & bit != 0) {
                const i = indexOf(node.datamap, bit);
                const old = node.entries[i];
                if (Context.eql(old.key, e.key)) {
                    out.entries = try replaced(Entry, a, node.entries, i, e);
                } else {
                    // two now share this place: both go a level down
                    added.* = true;
                    out.datamap &= ~bit;
                    out.nodemap |= bit;
                    out.entries = try removed(Entry, a, node.entries, i);
                    out.kids = try inserted(*const Node, a, node.kids, indexOf(node.nodemap, bit), try pair(a, shift + 5, old, e));
                }
            } else if (node.nodemap & bit != 0) {
                const i = indexOf(node.nodemap, bit);
                out.kids = try replaced(*const Node, a, node.kids, i, try putIn(a, node.kids[i], shift + 5, e, added));
            } else {
                added.* = true;
                out.datamap |= bit;
                out.entries = try inserted(Entry, a, node.entries, indexOf(node.datamap, bit), e);
            }
            return make(a, out);
        }

        /// A version without `key`; the same one if it is not there.
        pub fn remove(m: Self, a: Allocator, key: K) Allocator.Error!Self {
            const root = m.root orelse return m;
            const out = try removeIn(a, root, 0, Context.hash(key), key) orelse return m;
            return if (m.count == 1) empty else .{ .root = out, .count = m.count - 1, .marks = m.marks };
        }

        /// the node without `key`, or null if it was not below it
        fn removeIn(a: Allocator, node: *const Node, shift: u6, hash: u32, key: K) Allocator.Error!?*const Node {
            var out = node.*;
            if (shift >= 32) {
                for (node.entries, 0..) |x, i| if (Context.eql(x.key, key)) {
                    out.entries = try removed(Entry, a, node.entries, i);
                    return try make(a, out);
                };
                return null;
            }
            const bit = placeOf(hash, shift);
            if (node.datamap & bit != 0) {
                const i = indexOf(node.datamap, bit);
                if (!Context.eql(node.entries[i].key, key)) return null;
                out.datamap &= ~bit;
                out.entries = try removed(Entry, a, node.entries, i);
            } else if (node.nodemap & bit != 0) {
                const i = indexOf(node.nodemap, bit);
                const kid = try removeIn(a, node.kids[i], shift + 5, hash, key) orelse return null;
                if (kid.kids.len == 0 and kid.entries.len == 1) {
                    // an entry alone moves back up
                    out.nodemap &= ~bit;
                    out.datamap |= bit;
                    out.kids = try removed(*const Node, a, node.kids, i);
                    out.entries = try inserted(Entry, a, node.entries, indexOf(node.datamap, bit), kid.entries[0]);
                } else out.kids = try replaced(*const Node, a, node.kids, i, kid);
            } else return null;
            return try make(a, out);
        }

        /// Is every entry in `other`, with a value `same` accepts?
        pub fn within(m: Self, other: Self, same: *const fn (V, V) bool) bool {
            return if (m.root) |root| nodeWithin(root, other, same) else true;
        }

        fn nodeWithin(node: *const Node, other: Self, same: *const fn (V, V) bool) bool {
            for (node.entries) |e| if (!same(e.value, other.get(e.key) orelse return false)) return false;
            for (node.kids) |kid| if (!nodeWithin(kid, other, same)) return false;
            return true;
        }

        /// Copy the entries to `out`, which has room for exactly `count` of them.
        pub fn copyTo(m: Self, out: []Entry) void {
            std.debug.assert(out.len == m.count);
            var n: usize = 0;
            if (m.root) |root| copyNode(root, out, &n);
        }

        fn copyNode(node: *const Node, out: []Entry, n: *usize) void {
            @memcpy(out[n.*..][0..node.entries.len], node.entries);
            n.* += node.entries.len;
            for (node.kids) |kid| copyNode(kid, out, n);
        }
    };
}

/// hashes that collide on purpose: in the low bits, and in all of them
const Crowded = struct {
    pub fn hash(k: u32) u32 {
        return (k % 7) *% 0x40000000 +% (k % 97);
    }
    pub fn eql(a: u32, b: u32) bool {
        return a == b;
    }
};

test "put and remove against a model, earlier versions unchanged" {
    const Map = PMap(u32, u32, Crowded);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng: std.Random.DefaultPrng = .init(2);
    const r = prng.random();

    const Model = std.AutoHashMapUnmanaged(u32, u32);
    var model: Model = .empty;
    var m: Map = .empty;
    var kept: std.ArrayList(struct { Map, Model }) = .empty;
    for (0..30_000) |step| {
        const k = r.uintLessThan(u32, 2000);
        if (r.uintLessThan(u8, 5) < 3) {
            const v = r.int(u32);
            try model.put(a, k, v);
            m = try m.put(a, k, v);
        } else {
            _ = model.remove(k);
            m = try m.remove(a, k);
        }
        try std.testing.expectEqual(@as(usize, model.count()), m.count);
        if (step % 1000 == 0) try kept.append(a, .{ m, try model.clone(a) });
    }
    try kept.append(a, .{ m, model });
    for (kept.items) |pairs| {
        const map, const want = pairs;
        for (0..2000) |k| try std.testing.expectEqual(want.get(@intCast(k)), map.get(@intCast(k)));
        const entries = try a.alloc(Map.Entry, map.count);
        map.copyTo(entries);
        for (entries) |e| try std.testing.expectEqual(want.get(e.key).?, e.value);
    }
    // emptying it leaves nothing behind
    for (0..2000) |k| m = try m.remove(a, @intCast(k));
    try std.testing.expectEqual(@as(usize, 0), m.count);
    try std.testing.expect(m.root == null);
}
