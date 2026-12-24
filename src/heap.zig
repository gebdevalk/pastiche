//! The VM's memory: blocks of a few fixed sizes, reused as soon as they are freed, and a
//! collector that runs only when asked (`gc`).
//!
//! The collector is mark and sweep and moves nothing. It is conservative: any word that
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

pub const Heap = struct {
    /// free blocks of each size, each holding the address of the next
    heads: [sizes.len]usize = @splat(0),
    /// per size, the chunk whose untouched slots are being handed out
    open: [sizes.len]?*Chunk = @splat(null),
    /// every chunk, in order of address
    chunks: std.ArrayList(*Chunk) = .empty,
    /// bytes of the blocks handed out and not given back
    used: usize = 0,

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

    /// Put every slot of `c` that `pick` chose on its free list, lowest address first out.
    fn thread(h: *Heap, c: *const Chunk) void {
        var i = c.count();
        while (i > 0) {
            i -= 1;
            if (!c.free.isSet(i)) continue;
            const p = c.base + i * c.slot();
            @as(*usize, @ptrFromInt(p)).* = h.heads[c.class];
            h.heads[c.class] = p;
        }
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
        const p = h.heads[class];
        if (p != 0) {
            h.heads[class] = @as(*const usize, @ptrFromInt(p)).*;
            // a block starts empty: an old address left in its unused part would keep what it names
            const block: [*]u8 = @ptrFromInt(p);
            @memset(block[0..sizes[class]], 0);
            return block;
        }
        const c = if (h.open[class]) |c| c else blk: {
            const c = h.newChunk(chunk_len, class) orelse {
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
        @as(*usize, @ptrCast(@alignCast(m.ptr))).* = h.heads[class];
        h.heads[class] = @intFromPtr(m.ptr);
        h.used -= sizes[class];
    }

    // ---- collecting ----

    const Block = struct { at: usize, len: usize };

    /// Free every block that nothing in `roots` or on the machine stack leads to, and give
    /// chunks left empty back to the system.
    pub noinline fn collect(h: *Heap, roots: []const []const u8) Allocator.Error!void {
        // which slots are free already
        for (h.chunks.items) |c| {
            c.free = .initEmpty();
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
        try h.scan(&todo, here, low + size - here);

        while (todo.pop()) |b| try h.scan(&todo, b.at, b.len);
        h.sweep();
    }

    /// Mark the blocks the words of a range point into.
    fn scan(h: *Heap, todo: *std.ArrayList(Block), at: usize, len: usize) Allocator.Error!void {
        var p = std.mem.alignForward(usize, at, @sizeOf(usize));
        while (p + @sizeOf(usize) <= at + len) : (p += @sizeOf(usize)) {
            const word = @as(*const usize, @ptrFromInt(p)).*;
            const c = h.chunks.items[h.find(word) orelse continue];
            const slot = c.slot();
            const i = (word - c.base) / slot;
            if (i >= c.count() or c.free.isSet(i) or c.mark.isSet(i)) continue;
            c.mark.set(i);
            try todo.append(os, .{ .at = c.base + i * slot, .len = slot });
        }
    }

    fn sweep(h: *Heap) void {
        h.heads = @splat(0);
        h.used = 0;
        var kept: usize = 0;
        for (h.chunks.items) |c| {
            const begun = if (c.class == large) 1 else c.begun;
            var live: usize = 0;
            c.free = .initEmpty();
            for (0..begun) |i| {
                if (c.mark.isSet(i)) live += 1 else c.free.set(i);
            }
            if (live == 0) {
                if (c.class != large and h.open[c.class] == c) h.open[c.class] = null;
                release(c);
                continue;
            }
            h.used += live * c.slot();
            h.chunks.items[kept] = c;
            kept += 1;
        }
        h.chunks.shrinkRetainingCapacity(kept);
        // highest chunk first, so that low addresses are handed out first
        var i = kept;
        while (i > 0) {
            i -= 1;
            const c = h.chunks.items[i];
            if (c.class != large) h.thread(c);
        }
    }
};

comptime {
    if (builtin.os.tag != .linux) @compileError("the collector reads the stack with pthread_getattr_np");
}
extern "c" fn getcontext(ucp: *anyopaque) c_int;
extern "c" fn pthread_self() c_ulong;
extern "c" fn pthread_getattr_np(thread: c_ulong, attr: *anyopaque) c_int;
extern "c" fn pthread_attr_getstack(attr: *const anyopaque, addr: *usize, size: *usize) c_int;
extern "c" fn pthread_attr_destroy(attr: *anyopaque) c_int;
