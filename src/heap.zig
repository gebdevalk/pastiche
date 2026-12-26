//! The VM's memory: blocks of a few fixed sizes, reused as soon as they are freed, and a
//! collector that runs when asked (`gc`) and, between words, once the heap has grown
//! enough (vm.zig).
//!
//! The collector is mark and sweep and moves nothing. Sweeping is lazy: a collection only
//! finds what is live, and a chunk is swept when a block of its size is next wanted, so
//! the pause does not grow with the garbage. A chunk with nothing live is kept spare, to
//! be given any size again.
//!
//!  It is conservative: any word that
//! looks like the address of a block keeps that block. So nothing has to say where its
//! references are; what has to be true is that every reference to a block is a plain
//! pointer in another block, on the machine stack, or in a range given to `collect`.
//! Memory held only by a global variable or by another allocator is not looked at.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

const os = std.heap.page_allocator;
const chunk_len = 256 * 1024;
const page = std.heap.page_size_min;
/// block sizes, all multiples of 16; anything larger gets pages of its own
const sizes = [_]u32{ 16, 32, 48, 64, 80, 96, 128, 160, 192, 256, 320, 384, 512, 640, 768, 1024, 1536, 2048, 3072, 4096, 6144, 8192 };
const max_small = sizes[sizes.len - 1];
const large: u8 = 0xff;
/// the size class for a length, by sixteens
const class_of = blk: {
    @setEvalBranchQuota(20000);
    var t: [max_small / 16 + 1]u8 = undefined;
    var c: u8 = 0;
    for (&t, 0..) |*x, i| {
        if (i * 16 > sizes[c]) c += 1;
        x.* = c;
    }
    break :blk t;
};
const Bits = std.StaticBitSet(chunk_len / sizes[0]);

const Chunk = struct {
    base: usize,
    len: usize,
    class: u8,
    /// slots handed out at least once; the rest are untouched, and zero
    begun: usize = 0,
    free: Bits,
    mark: Bits,
    /// marked but not swept: of the first `sweep_to` slots, the unmarked ones are garbage
    pending: bool = false,
    sweep_to: usize = 0,
    /// the next chunk waiting to be swept, or the next spare one
    next: ?*Chunk = null,

    fn slot(c: *const Chunk) usize {
        return if (c.class == large) c.len else sizes[c.class];
    }
    fn count(c: *const Chunk) usize {
        return c.len / c.slot();
    }
    fn bytes(c: *const Chunk) [*]align(page) u8 {
        return @ptrFromInt(c.base);
    }
};

/// Clear a block eight bytes at a time. `@memset` becomes a byte at a time loop here,
/// which cost a quarter of the time of code that allocates much.
fn zero(p: []u8) void {
    const words = @as([*]align(1) u64, @ptrCast(p.ptr))[0 .. p.len / 8];
    for (words) |*w| @as(*volatile align(1) u64, w).* = 0;
    for (p[words.len * 8 ..]) |*b| b.* = 0;
}

pub const Heap = struct {
    /// free blocks of each size, each holding the address of the next
    heads: [sizes.len]usize = @splat(0),
    /// per size, the chunk whose untouched slots are being handed out
    open: [sizes.len]?*Chunk = @splat(null),
    /// every chunk, in order of address
    chunks: std.ArrayList(*Chunk) = .empty,
    /// bytes of the blocks handed out and not given back
    used: usize = 0,
    /// per size, the chunks still to be swept
    unswept: [sizes.len]?*Chunk = @splat(null),
    /// how many of those there are
    pending: usize = 0,
    /// chunks with nothing in them, for any size
    spare: ?*Chunk = null,
    /// how much to keep in them whatever is in use
    keep: usize = 128 << 20,

    pub fn allocator(h: *Heap) Allocator {
        return .{ .ptr = h, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    pub fn deinit(h: *Heap) void {
        for (h.chunks.items) |c| release(c);
        h.chunks.deinit(os);
        h.* = .{};
    }

    fn release(c: *Chunk) void {
        std.posix.munmap(c.bytes()[0..c.len]);
        os.destroy(c);
    }

    fn classOf(n: usize, a: Alignment) u8 {
        if (n > max_small or a.toByteUnits() > 16) return large;
        return class_of[(n + 15) / 16];
    }

    /// the chunk `addr` is in, by index
    fn find(h: *const Heap, addr: usize) ?usize {
        var lo: usize = 0;
        var hi: usize = h.chunks.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (h.chunks.items[mid].base <= addr) lo = mid + 1 else hi = mid;
        }
        if (lo == 0) return null;
        const c = h.chunks.items[lo - 1];
        return if (addr - c.base < c.len) lo - 1 else null;
    }

    fn newChunk(h: *Heap, len: usize, class: u8) ?*Chunk {
        // the pages at once: a fault for each would cost more than the work done in them
        const mem = std.posix.mmap(null, len, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .POPULATE = true }, -1, 0) catch return null;
        const c = os.create(Chunk) catch {
            std.posix.munmap(mem);
            return null;
        };
        c.* = .{ .base = @intFromPtr(mem.ptr), .len = len, .class = class, .free = .initEmpty(), .mark = .initEmpty() };
        var at: usize = 0;
        while (at < h.chunks.items.len and h.chunks.items[at].base < c.base) at += 1;
        h.chunks.insert(os, at, c) catch {
            release(c);
            return null;
        };
        return c;
    }

    /// Put what the last collection did not mark in `c` on its free list, lowest address
    /// first out.
    fn sweepChunk(h: *Heap, c: *Chunk) void {
        var i = c.sweep_to;
        while (i > 0) {
            i -= 1;
            if (c.mark.isSet(i)) continue;
            const p = c.base + i * c.slot();
            @as(*usize, @ptrFromInt(p)).* = h.heads[c.class];
            h.heads[c.class] = p;
        }
        c.pending = false;
        h.pending -= 1;
    }

    /// Sweep chunks of one size until there is a free block of it, or none is left.
    fn sweepSome(h: *Heap, class: u8) void {
        while (h.heads[class] == 0) {
            const c = h.unswept[class] orelse return;
            h.unswept[class] = c.next;
            if (c.pending) h.sweepChunk(c);
        }
    }

    /// A chunk for blocks of one size: a spare one, or a new one.
    fn smallChunk(h: *Heap, class: u8) ?*Chunk {
        const c = h.spare orelse return h.newChunk(chunk_len, class);
        h.spare = c.next;
        // untouched slots are zero
        zero(c.bytes()[0..c.len]);
        c.* = .{ .base = c.base, .len = c.len, .class = class, .free = .initEmpty(), .mark = .initEmpty() };
        return c;
    }

    fn alloc(ctx: *anyopaque, n: usize, a: Alignment, _: usize) ?[*]u8 {
        const h: *Heap = @ptrCast(@alignCast(ctx));
        const class = classOf(n, a);
        if (class == large) {
            if (a.toByteUnits() > page) return null;
            const c = h.newChunk(std.mem.alignForward(usize, @max(n, 1), page), large) orelse return null;
            h.used += c.len;
            return c.bytes();
        }
        h.used += sizes[class];
        if (h.heads[class] == 0) h.sweepSome(class);
        const p = h.heads[class];
        if (p != 0) {
            h.heads[class] = @as(*const usize, @ptrFromInt(p)).*;
            // a block starts empty: an old address left in its unused part would keep what it names
            const block: [*]u8 = @ptrFromInt(p);
            zero(block[0..sizes[class]]);
            return block;
        }
        const c = if (h.open[class]) |c| c else blk: {
            const c = h.smallChunk(class) orelse {
                h.used -= sizes[class];
                return null;
            };
            h.open[class] = c;
            break :blk c;
        };
        const at = c.base + c.begun * sizes[class];
        c.begun += 1;
        if (c.begun == c.count()) h.open[class] = null;
        return @ptrFromInt(at);
    }

    /// A block stays where it is as long as its new length is of the same size.
    fn resize(_: *anyopaque, m: []u8, a: Alignment, n: usize, _: usize) bool {
        const class = classOf(m.len, a);
        if (class != classOf(n, a)) return false;
        return class != large or std.mem.alignForward(usize, m.len, page) == std.mem.alignForward(usize, n, page);
    }

    fn remap(ctx: *anyopaque, m: []u8, a: Alignment, n: usize, ra: usize) ?[*]u8 {
        return if (resize(ctx, m, a, n, ra)) m.ptr else null;
    }

    fn free(ctx: *anyopaque, m: []u8, a: Alignment, _: usize) void {
        const h: *Heap = @ptrCast(@alignCast(ctx));
        const class = classOf(m.len, a);
        if (class == large) {
            const i = h.find(@intFromPtr(m.ptr)).?;
            h.used -= h.chunks.items[i].len;
            release(h.chunks.orderedRemove(i));
            return;
        }
        // swept first, or the sweep would find the block and list it a second time
        if (h.pending > 0) {
            const c = h.chunks.items[h.find(@intFromPtr(m.ptr)).?];
            if (c.pending) h.sweepChunk(c);
        }
        @as(*usize, @ptrCast(@alignCast(m.ptr))).* = h.heads[class];
        h.heads[class] = @intFromPtr(m.ptr);
        h.used -= sizes[class];
    }

    // ---- collecting ----

    const Block = struct { at: usize, len: usize };

    /// Free every block that nothing in `roots` or on the machine stack leads to, and give
    /// chunks left empty back to the system.
    /// When it is asked for on another stack than the thread's, `other` says where that one
    /// ends and where the thread's was left.
    pub noinline fn collect(h: *Heap, roots: []const []const u8, other: ?struct { usize, usize }) Allocator.Error!void {
        // which slots are free already
        for (h.chunks.items) |c| {
            c.free = .initEmpty();
            // what was never swept is as free as it was found to be
            if (c.pending) for (0..c.sweep_to) |i| {
                if (!c.mark.isSet(i)) c.free.set(i);
            };
            c.mark = .initEmpty();
            if (c.class != large) for (c.begun..c.count()) |i| c.free.set(i);
        }
        for (h.heads) |head| {
            var p = head;
            while (p != 0) : (p = @as(*const usize, @ptrFromInt(p)).*) {
                const c = h.chunks.items[h.find(p).?];
                c.free.set((p - c.base) / c.slot());
            }
        }

        var todo: std.ArrayList(Block) = .empty;
        defer todo.deinit(os);
        for (roots) |r| try h.scan(&todo, @intFromPtr(r.ptr), r.len);

        // the registers, then the stack from here up to where it began
        var regs: [1024]u8 align(16) = undefined;
        if (getcontext(&regs) != 0) return;
        var attr: [128]u8 align(16) = undefined;
        if (pthread_getattr_np(pthread_self(), &attr) != 0) return;
        defer _ = pthread_attr_destroy(&attr);
        var low: usize = 0;
        var size: usize = 0;
        if (pthread_attr_getstack(&attr, &low, &size) != 0) return;
        const here = @intFromPtr(&regs);
        if (other) |o| {
            try h.scan(&todo, here, o[0] - here);
            try h.scan(&todo, o[1], low + size - o[1]);
        } else try h.scan(&todo, here, low + size - here);

        while (todo.pop()) |b| try h.scan(&todo, b.at, b.len);
        h.settle();
    }

    /// Mark the blocks the words of a range point into.
    fn scan(h: *Heap, todo: *std.ArrayList(Block), at: usize, len: usize) Allocator.Error!void {
        const chunks = h.chunks.items;
        if (chunks.len == 0) return;
        // most words are nowhere near the heap, and need no more than this to tell
        const low = chunks[0].base;
        const span = chunks[chunks.len - 1].base + chunks[chunks.len - 1].len - low;
        var p = std.mem.alignForward(usize, at, @sizeOf(usize));
        while (p + @sizeOf(usize) <= at + len) : (p += @sizeOf(usize)) {
            const word = @as(*const usize, @ptrFromInt(p)).*;
            if (word -% low >= span) continue;
            const c = h.chunks.items[h.find(word) orelse continue];
            const slot = c.slot();
            const i = (word - c.base) / slot;
            if (i >= c.count() or c.free.isSet(i) or c.mark.isSet(i)) continue;
            c.mark.set(i);
            try todo.append(os, .{ .at = c.base + i * slot, .len = slot });
        }
    }

    /// After marking: count what is live, give back the large blocks that are not, and
    /// line the rest up to be swept when wanted.
    fn settle(h: *Heap) void {
        h.heads = @splat(0);
        h.unswept = @splat(null);
        h.pending = 0;
        h.spare = null;
        h.used = 0;
        var kept: usize = 0;
        var spares: usize = 0;
        for (h.chunks.items) |c| {
            const live = c.mark.count();
            c.pending = false;
            if (c.class == large) {
                if (live == 0) {
                    release(c);
                    continue;
                }
                h.used += c.len;
            } else if (live == 0) {
                if (h.open[c.class] == c) h.open[c.class] = null;
                c.begun = 0;
                c.next = h.spare;
                h.spare = c;
                spares += 1;
            } else {
                h.used += live * c.slot();
                if (live < c.begun) {
                    c.pending = true;
                    c.sweep_to = c.begun;
                    h.pending += 1;
                }
            }
            h.chunks.items[kept] = c;
            kept += 1;
        }
        h.chunks.shrinkRetainingCapacity(kept);
        // highest chunk first, so that low addresses are used first
        var i = kept;
        while (i > 0) {
            i -= 1;
            const c = h.chunks.items[i];
            if (!c.pending) continue;
            c.next = h.unswept[c.class];
            h.unswept[c.class] = c;
        }
        // more spare chunks than are likely to be wanted go back to the system
        const want = @max(h.used, h.keep) / chunk_len;
        while (spares > want) : (spares -= 1) {
            const c = h.spare.?;
            h.spare = c.next;
            release(h.chunks.orderedRemove(h.find(c.base).?));
        }
    }
};

test "live blocks keep what is in them through collections" {
    var h: Heap = .{ .keep = 1 << 20 };
    defer h.deinit();
    const a = h.allocator();
    var prng: std.Random.DefaultPrng = .init(3);
    const r = prng.random();

    var held: [3000]?[]usize = @splat(null);
    var tags: [3000]usize = @splat(0);
    const check = struct {
        fn all(items: []const ?[]usize, want: []const usize) !void {
            for (items, want) |m, tag| if (m) |words| for (words) |w| try std.testing.expectEqual(tag, w);
        }
    }.all;

    for (0..200_000) |step| {
        const i = r.uintLessThan(usize, held.len);
        if (held[i]) |words| {
            try check(held[i .. i + 1], tags[i .. i + 1]);
            // given back, or only forgotten and left to the collector
            if (r.boolean()) a.free(words);
            held[i] = null;
        } else {
            const n = if (r.uintLessThan(u16, 500) == 0) 2000 else 1 + r.uintLessThan(usize, if (step % 40_000 < 20_000) 8 else 200);
            const words = try a.alloc(usize, n);
            tags[i] = step * 2 + 1;
            @memset(words, tags[i]);
            held[i] = words;
        }
        if (step % 7919 == 0) {
            try h.collect(&.{std.mem.asBytes(&held)}, null);
            try check(&held, &tags);
        }
    }
    try check(&held, &tags);
}

comptime {
    if (builtin.os.tag != .linux) @compileError("the collector reads the stack with pthread_getattr_np");
}
extern "c" fn getcontext(ucp: *anyopaque) c_int;
extern "c" fn pthread_self() c_ulong;
extern "c" fn pthread_getattr_np(thread: c_ulong, attr: *anyopaque) c_int;
extern "c" fn pthread_attr_getstack(attr: *const anyopaque, addr: *usize, size: *usize) c_int;
extern "c" fn pthread_attr_destroy(attr: *anyopaque) c_int;
