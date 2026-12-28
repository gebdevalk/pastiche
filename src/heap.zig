//! The VM's memory: blocks of a few fixed sizes, reused as soon as they are freed, and a
//! collector that runs when asked (`gc`) and, between words, once the heap has grown
//! enough (vm.zig).
//!
//! The collector is mark and sweep and moves nothing. Sweeping is lazy: a collection only
//! finds what is live, and a chunk is swept when a block of its size is next wanted, so
//! the pause does not grow with the garbage. A chunk with nothing live is kept spare, to
//! be given any size again.
//!
//! Marking takes turns with the program, as a task does: it stops after a fraction of a
//! millisecond (`turn`) and goes on from there later. Its state is a list of blocks still
//! to be looked at (`Todo`), so it needs no stack of its own. What the program changes
//! meanwhile is found by asking the system which pages were written to (system.zig), so
//! nothing has to be told of a change: not by the VM, compiled code or Zig. Such pages are
//! gone over again, until few are left. Then comes the one pause (`finish`), in which
//! those few, the stacks and what they lead to are marked.
//!
//! Until then nothing is freed, and new blocks come from chunks of their own (`young`), so
//! what was free in the others stays as it was found. Where the system cannot say what was
//! written to, all is marked in one pause (`collect`).
//!
//! It is conservative: any word that looks like the address of a block keeps that block.
//! So nothing has to say where its references are; what has to be true is that every
//! reference to a block is a plain pointer in another block, on the machine stack, or in a
//! range given to `begin`, `finish` and `collect`. Memory held only by a global variable or
//! by another allocator is not looked at.
const std = @import("std");
const system = @import("system.zig");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

const os = std.heap.page_allocator;
const chunk_shift = 18;
const chunk_len = 1 << chunk_shift;
const page = system.page;
/// the room for addresses that is asked for, of which only what is used takes memory
const region_most = if (@sizeOf(usize) >= 8) 256 << 30 else 1 << 30;
const region_least = 1 << 28;
/// block sizes, all multiples of 16; anything larger gets chunks of its own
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

/// how much is looked at between two looks at the clock
const stride = 8 << 10;
/// go over the changed pages again while they hold more than this, but not for ever, and
/// with less than `some` only as long as it gets less
const few = 128 << 10;
const some = 1 << 20;
const max_rounds = 8;
/// how many places are asked about at once, and how many are left alone again at once,
/// which takes longer
const window = 64;
const end_window = 16;
/// how many new ones are first watched at once, which takes longest
const new_window = 6;
/// how much is given back at once
const clean_step = 1 << 20;

pub const default_floor = 128 << 20;

const Chunk = struct {
    base: usize,
    len: usize,
    class: u8,
    slot: usize,
    count: usize,
    /// slots handed out at least once; the rest are untouched, and zero
    begun: usize = 0,
    /// the collection `free`, `mark` and `live` are of
    epoch: usize = 0,
    free: Bits = .initEmpty(),
    mark: Bits = .initEmpty(),
    live: usize = 0,
    /// marked but not swept: of the first `sweep_to` slots, the unmarked ones are garbage
    pending: bool = false,
    sweep_to: usize = 0,
    /// begun since marking did: every slot of `begun` is in use, and none is free again
    young: bool = false,
    /// writes to it are noticed
    watched: bool = false,
    /// the next chunk waiting to be swept, the next spare one, or the next to give back
    next: ?*Chunk = null,

    fn bytes(c: *const Chunk) [*]align(page) u8 {
        return @ptrFromInt(c.base);
    }
    /// how many places it takes
    fn places(c: *const Chunk) usize {
        return (c.len + chunk_len - 1) >> chunk_shift;
    }
    /// is there a block in slot `i`?
    inline fn taken(c: *const Chunk, i: usize) bool {
        return if (c.young) i < c.begun else !c.free.isSet(i);
    }
    fn shape(c: *Chunk, class: u8) void {
        c.class = class;
        c.slot = if (class == large) c.len else sizes[class];
        c.count = c.len / c.slot;
    }
};

/// Clear a block eight bytes at a time. `@memset` becomes a byte at a time loop here,
/// which cost a quarter of the time of code that allocates much.
fn zero(p: []u8) void {
    const words = @as([*]align(1) u64, @ptrCast(p.ptr))[0 .. p.len / 8];
    for (words) |*w| @as(*align(1) volatile u64, w).* = 0;
    for (p[words.len * 8 ..]) |*b| b.* = 0;
}

/// The memory still to be looked at, last in first out. In pieces, so that it grows without
/// a moment in which all of it is copied.
const Todo = struct {
    const Block = struct { at: usize, len: usize };
    const Piece = struct {
        items: [4000]Block,
        n: usize,
        below: ?*Piece,
    };
    top: ?*Piece = null,
    /// an empty one, kept so as not to ask for it again and again
    kept: ?*Piece = null,

    fn push(t: *Todo, b: Block) Allocator.Error!void {
        const p = if (t.top) |p| if (p.n < p.items.len) p else try t.grow() else try t.grow();
        p.items[p.n] = b;
        p.n += 1;
    }
    noinline fn grow(t: *Todo) Allocator.Error!*Piece {
        const p = t.kept orelse try os.create(Piece);
        t.kept = null;
        p.n = 0;
        p.below = t.top;
        t.top = p;
        return p;
    }
    fn pop(t: *Todo) ?Block {
        const p = t.top orelse return null;
        p.n -= 1;
        const b = p.items[p.n];
        if (p.n == 0) {
            t.top = p.below;
            if (t.kept) |k| os.destroy(k);
            t.kept = p;
        }
        return b;
    }
    fn deinit(t: *Todo) void {
        while (t.pop()) |_| {}
        if (t.kept) |k| os.destroy(k);
        t.* = .{};
    }
};

/// Where another machine stack than the thread's own ends, when that one is in use, and
/// where the thread's own was left.
pub const Other = struct { usize, usize };

/// How to collect. `PASTICHE_GC` in the environment can say so.
pub const How = enum {
    /// in turns, where that can be
    turns,
    /// all in one pause
    stop,
    /// in turns, often, and see each time that nothing was missed
    check,
};

pub const Heap = struct {
    /// where the chunks are, each at a multiple of `chunk_len`, and what was asked for
    base: usize = 0,
    room: usize = 0,
    got: usize = 0,
    /// how many places have been used
    top: usize = 0,
    /// the chunk at each place; a large one has several
    table: [*]?*Chunk = undefined,
    /// places below `top` that are not in use, in order, no two next to each other
    gaps: std.ArrayList(Gap) = .empty,

    /// free blocks of each size, each holding the address of the next
    heads: [sizes.len]usize = @splat(0),
    /// per size, the chunk whose untouched slots are being handed out
    open: [sizes.len]?*Chunk = @splat(null),
    /// every chunk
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
    keep: usize = default_floor,

    how: How = .turns,
    /// no collection by itself while less than this is in use
    floor: usize = default_floor,
    /// the bytes in use at which something is to be done, and at which to begin the next
    due: usize = 0,
    limit: usize = 0,
    phase: Phase = .idle,
    watch: system.Watch = .{},
    todo: Todo = .{},
    /// a block was marked that there was no memory to note down
    lost: bool = false,
    /// the system stopped telling what was written to: mark again from the start
    broken: bool = false,
    epoch: usize = 0,
    /// the place a round has come to, how many there have been, and what this one found
    /// and the one before it
    at: usize = 0,
    rounds: usize = 0,
    changed: usize = 0,
    before: usize = 0,
    /// how much was in use when it began, and what has been looked at of that
    began: usize = 0,
    seen: usize = 0,
    /// chunks whose memory goes back to the system, and how much of the first one has
    doomed: ?*Chunk = null,
    gone: usize = 0,

    const Gap = struct { at: u32, n: u32 };
    const Phase = enum {
        idle,
        /// having writes noticed
        watching,
        /// going over what is live
        marking,
        /// only what was changed since the last look is left, and it is little
        ready,
        /// giving memory back, and no longer having writes noticed
        cleaning,
    };
    /// What is to be done next.
    pub const Next = enum {
        nothing,
        /// `turn`
        turn,
        /// `begin`
        begin,
        /// `finish`
        finish,
        /// `collect`, as it cannot be done in turns
        collect,
    };

    pub fn allocator(h: *Heap) Allocator {
        return .{ .ptr = h, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    pub fn deinit(h: *Heap) void {
        h.watch.close();
        for (h.chunks.items) |c| os.destroy(c);
        while (h.doomed) |c| {
            h.doomed = c.next;
            os.destroy(c);
        }
        h.chunks.deinit(os);
        h.gaps.deinit(os);
        h.todo.deinit();
        if (h.room != 0) {
            system.unreserve(h.got, h.room + chunk_len);
            system.unreserve(@intFromPtr(h.table), tableLen(h.room));
        }
        h.* = .{};
    }

    // ---- places for chunks ----

    fn tableLen(room: usize) usize {
        return std.mem.alignForward(usize, (room >> chunk_shift) * @sizeOf(?*Chunk), std.heap.page_size_max);
    }

    /// Ask for the room all chunks will be in.
    noinline fn reserve(h: *Heap) bool {
        var room: usize = region_most;
        // one more than it says, as it is to begin at a multiple of a chunk
        const got = while (room >= region_least) : (room /= 2) {
            if (system.reserve(room + chunk_len)) |x| break x;
        } else return false;
        const table = system.zeroed(tableLen(room)) orelse {
            system.unreserve(got, room + chunk_len);
            return false;
        };
        h.got = got;
        h.base = std.mem.alignForward(usize, got, chunk_len);
        h.room = room;
        h.table = @ptrFromInt(table);
        if (h.how == .turns) if (std.c.getenv("PASTICHE_GC")) |v| {
            if (std.meta.stringToEnum(How, std.mem.span(v))) |x| h.how = x;
        };
        return true;
    }

    /// `n` places in a row: the first gap they fit in, or new ones.
    fn take(h: *Heap, n: usize) ?usize {
        if (h.room == 0 and !h.reserve()) return null;
        for (h.gaps.items, 0..) |*g, i| if (g.n >= n) {
            const at = g.at;
            g.at += @intCast(n);
            g.n -= @intCast(n);
            if (g.n == 0) _ = h.gaps.orderedRemove(i);
            return at;
        };
        if (h.top + n > h.room >> chunk_shift) return null;
        h.top += n;
        return h.top - n;
    }

    fn giveBack(h: *Heap, at: usize, n: usize) void {
        @memset(h.table[at .. at + n], null);
        var lo: usize = 0;
        var hi = h.gaps.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (h.gaps.items[mid].at < at) lo = mid + 1 else hi = mid;
        }
        const joins = lo > 0 and h.gaps.items[lo - 1].at + h.gaps.items[lo - 1].n == at;
        if (joins) h.gaps.items[lo - 1].n += @intCast(n) else {
            // with no memory to note them these places are never used again
            h.gaps.insert(os, lo, .{ .at = @intCast(at), .n = @intCast(n) }) catch return;
            lo += 1;
        }
        const g = &h.gaps.items[lo - 1];
        if (lo < h.gaps.items.len and g.at + g.n == h.gaps.items[lo].at) {
            g.n += h.gaps.items[lo].n;
            _ = h.gaps.orderedRemove(lo);
        }
        if (g.at + g.n == h.top) {
            h.top = g.at;
            _ = h.gaps.orderedRemove(lo - 1);
        }
    }

    /// the chunk `addr` is in
    inline fn find(h: *const Heap, addr: usize) ?*Chunk {
        const off = addr -% h.base;
        if (off >= h.top << chunk_shift) return null;
        return h.table[off >> chunk_shift];
    }

    fn newChunk(h: *Heap, len: usize, class: u8) ?*Chunk {
        const c = os.create(Chunk) catch return null;
        c.* = .{ .base = 0, .len = len, .class = class, .slot = 0, .count = 0 };
        c.shape(class);
        h.chunks.ensureUnusedCapacity(os, 1) catch {
            os.destroy(c);
            return null;
        };
        const n = c.places();
        const at = h.take(n) orelse {
            os.destroy(c);
            return null;
        };
        c.base = h.base + (at << chunk_shift);
        if (!system.commit(c.base, len)) {
            h.giveBack(at, n);
            os.destroy(c);
            return null;
        }
        if (class == large) c.begun = 1;
        h.fresh(c);
        @memset(h.table[at .. at + n], c);
        h.chunks.appendAssumeCapacity(c);
        return c;
    }

    /// A chunk that has just been given a size.
    fn fresh(h: *const Heap, c: *Chunk) void {
        c.young = h.marking();
        c.pending = false;
        c.next = null;
        if (c.young) {
            c.epoch = h.epoch;
            c.mark = .initEmpty();
            c.live = 0;
        }
    }

    fn release(h: *Heap, c: *Chunk) void {
        system.decommit(c.base, c.places() << chunk_shift);
        h.giveBack((c.base - h.base) >> chunk_shift, c.places());
        os.destroy(c);
    }

    // ---- blocks ----

    fn classOf(n: usize, a: Alignment) u8 {
        if (n > max_small or a.toByteUnits() > 16) return large;
        return class_of[(n + 15) / 16];
    }

    /// Put what the last collection did not mark in `c` on its free list, lowest address
    /// first out.
    fn sweepChunk(h: *Heap, c: *Chunk) void {
        var i = c.sweep_to;
        while (i > 0) {
            i -= 1;
            if (c.mark.isSet(i)) continue;
            const p = c.base + i * c.slot;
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
        c.shape(class);
        h.fresh(c);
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
        if (c.begun == c.count) h.open[class] = null;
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
        const size = if (class == large) std.mem.alignForward(usize, @max(m.len, 1), page) else sizes[class];
        h.used -= size;
        // what is free stays as it is while marking, which then finds that nothing leads here
        if (h.marking()) return;
        if (class == large) {
            const c = h.find(@intFromPtr(m.ptr)).?;
            _ = h.chunks.swapRemove(std.mem.indexOfScalar(*Chunk, h.chunks.items, c).?);
            h.release(c);
            return;
        }
        // swept first, or the sweep would find the block and list it a second time
        if (h.pending > 0) {
            const c = h.find(@intFromPtr(m.ptr)).?;
            if (c.pending) h.sweepChunk(c);
        }
        @as(*usize, @ptrCast(@alignCast(m.ptr))).* = h.heads[class];
        h.heads[class] = @intFromPtr(m.ptr);
    }

    // ---- collecting ----

    fn marking(h: *const Heap) bool {
        return h.phase == .marking or h.phase == .ready;
    }

    /// What to do now. With `early` there is time to spare, so begin before it is needed.
    pub fn next(h: *Heap, early: bool) Next {
        if (h.limit == 0) h.settleLimit();
        return switch (h.phase) {
            .idle => {
                if (h.used < if (early) h.limit - h.limit / 4 else h.limit) {
                    h.due = h.limit;
                    return .nothing;
                }
                if (h.how == .stop or h.room == 0 or !h.watch.open(h.base, h.room)) return .collect;
                h.phase = .watching;
                h.at = 0;
                return .turn;
            },
            .watching => if (h.at < h.top) .turn else .begin,
            .marking, .cleaning => .turn,
            .ready => .finish,
        };
    }

    fn settleLimit(h: *Heap) void {
        h.limit = if (h.how == .check) h.used + (256 << 10) else @max(h.floor, h.used *| 2);
        h.due = h.limit;
    }

    /// Go on for a while with what does not need the program to say where its references
    /// are, until `clock` says `until`.
    pub noinline fn turn(h: *Heap, until: i128, clock: *const fn () i128) void {
        const seen = h.seen;
        const used = h.used;
        while (true) {
            switch (h.phase) {
                .watching => {
                    if (h.at >= h.top) break;
                    h.watchSome();
                },
                .marking => h.markSome(),
                .cleaning => h.cleanSome(),
                .idle, .ready => break,
            }
            if (clock() >= until) break;
        }
        // as much may be made before the next turn as lets the marking be done by the time
        // half as much again is in use as when it began
        const step = switch (h.phase) {
            .marking => blk: {
                // the less is changed between two rounds, the sooner there is little left
                if (h.rounds > 0) break :blk 32 << 10;
                const left = h.began -| h.seen;
                const room = (h.began + h.began / 2) -| used;
                break :blk std.math.clamp(@as(u64, room) * (h.seen - seen) / @max(left, 1), 16 << 10, 1 << 20);
            },
            .idle => {
                h.due = h.limit;
                return;
            },
            .cleaning => 1 << 20,
            .watching, .ready => 0,
        };
        h.due = used + step;
    }

    /// how far apart references are
    const word = @sizeOf(usize);

    /// Have writes noticed in the next chunks. Not in spare ones, which nothing refers to.
    fn watchSome(h: *Heap) void {
        const to = @min(h.at + window, h.top);
        while (h.at < to) {
            const from = h.at;
            while (h.at < to) : (h.at += 1) {
                const c = h.inUse(h.at) orelse break;
                c.watched = true;
            }
            if (h.at == from) h.at += 1 else if (!h.watch.begin(h.address(from), h.address(h.at))) h.broken = true;
        }
    }
    /// the chunk at a place, if there are blocks in it
    fn inUse(h: *const Heap, at: usize) ?*Chunk {
        const c = h.table[at] orelse return null;
        return if (c.begun > 0) c else null;
    }
    fn address(h: *const Heap, at: usize) usize {
        return h.base + (at << chunk_shift);
    }

    /// Note what is free, and mark what the roots and the machine stack point to. From here
    /// until `finish` nothing is freed.
    pub noinline fn begin(h: *Heap, roots: []const []const u8, other: ?Other) void {
        var regs: system.Registers = @splat(0);
        system.registers(&regs);
        h.phase = .marking;
        h.start();
        h.open = @splat(null);
        h.scanRoots(roots, &regs, other);
    }

    fn start(h: *Heap) void {
        h.epoch += 1;
        h.began = h.used;
        h.seen = 0;
        h.rounds = 0;
        h.changed = 0;
        for (h.heads) |head| {
            var p = head;
            while (p != 0) : (p = @as(*const usize, @ptrFromInt(p)).*) {
                const c = h.find(p).?;
                h.ready(c);
                c.free.set((p - c.base) / c.slot);
            }
        }
        h.heads = @splat(0);
        h.unswept = @splat(null);
        h.pending = 0;
    }

    /// Make `c` ready to be marked, if this collection has not yet: note which of its slots
    /// are free apart from those in the free lists, which `start` has added.
    inline fn ready(h: *Heap, c: *Chunk) void {
        if (c.epoch != h.epoch) h.prepare(c);
    }
    noinline fn prepare(h: *Heap, c: *Chunk) void {
        c.epoch = h.epoch;
        c.free = .initEmpty();
        if (c.class != large) {
            // what was never swept is as free as it was found to be
            if (c.pending) {
                c.free.setRangeValue(.{ .start = 0, .end = c.sweep_to }, true);
                c.free.setIntersection(c.mark.complement());
            }
            c.free.setRangeValue(.{ .start = c.begun, .end = c.count }, true);
        }
        c.pending = false;
        c.mark = .initEmpty();
        c.live = 0;
    }

    fn scanRoots(h: *Heap, roots: []const []const u8, regs: *const system.Registers, other: ?Other) void {
        for (roots) |r| h.scan(@intFromPtr(r.ptr), r.len);
        h.scan(@intFromPtr(regs), @sizeOf(system.Registers));
        // the stack from here up to where it began
        const here = @intFromPtr(regs);
        const last = system.stackEnd();
        if (other) |o| {
            h.scan(here, o[0] - here);
            h.scan(o[1], last - o[1]);
        } else h.scan(here, last - here);
    }

    /// Mark the blocks the words of a range point into.
    /// Aligned, as its loop is most of a collection, and was a fifth slower in builds
    /// where it happened to start elsewhere.
    noinline fn scan(h: *Heap, from: usize, len: usize) align(64) void {
        const low = h.base;
        const span = h.top << chunk_shift;
        var p = std.mem.alignForward(usize, from, word);
        while (p + word <= from + len) : (p += word) {
            const w = @as(*const usize, @ptrFromInt(p)).*;
            // most words are nowhere near the heap, and need no more than this to tell
            const off = w -% low;
            if (off >= span) continue;
            const c = h.table[off >> chunk_shift] orelse continue;
            h.ready(c);
            const i = (w - c.base) / c.slot;
            if (i >= c.count or c.mark.isSet(i) or !c.taken(i)) continue;
            c.mark.set(i);
            c.live += 1;
            h.look(c.base + i * c.slot, c.slot);
        }
    }

    fn look(h: *Heap, at: usize, len: usize) void {
        h.todo.push(.{ .at = at, .len = len }) catch {
            h.lost = true;
        };
    }

    /// Look at up to `stride` bytes of what is noted down. False if there is nothing.
    fn trace(h: *Heap) bool {
        var done: usize = 0;
        while (done < stride) {
            const b = h.todo.pop() orelse break;
            const len = @min(b.len, stride);
            // the rest of a large block another time
            if (b.len > len) h.look(b.at + len, b.len - len);
            h.scan(b.at, len);
            done += len;
        }
        h.seen += done;
        return done > 0;
    }

    fn traceAll(h: *Heap) void {
        while (true) {
            while (h.trace()) {}
            if (!h.lost) return;
            // somewhere there are marked blocks that were not looked at: look at them all
            h.lost = false;
            for (h.chunks.items) |c| if (c.epoch == h.epoch) {
                h.again(c.base, c.base + c.len);
                while (h.trace()) {}
            };
        }
    }

    /// A piece of the marking: what is noted down, or the next part of a round.
    fn markSome(h: *Heap) void {
        if (h.trace()) return;
        if (h.lost) return h.traceAll();
        if (h.rounds > 0 and h.at < h.top) return h.roundSome(true);
        const enough = h.changed <= few or (h.changed <= some and h.changed > h.before - h.before / 4);
        if (h.rounds > 0 and (enough or h.rounds >= max_rounds)) {
            h.phase = .ready;
            return;
        }
        h.rounds += 1;
        h.before = if (h.rounds == 1) std.math.maxInt(usize) else h.changed;
        h.changed = 0;
        h.at = 0;
    }

    /// Note down what is marked in the pages written to, in the next chunks. If `more` is
    /// to follow, have it noticed when they are written to after this.
    fn roundSome(h: *Heap, more: bool) void {
        const to = @min(h.at + window, h.top);
        var new: usize = 0;
        while (h.at < to and new < new_window) {
            const first = h.inUse(h.at) orelse {
                h.at += 1;
                continue;
            };
            const from = h.at;
            const watched = first.watched;
            while (h.at < to) : (h.at += 1) {
                const c = h.inUse(h.at) orelse break;
                if (c.watched != watched) break;
                if (!watched and more) {
                    if (new == new_window) break;
                    new += 1;
                }
            }
            const a = h.address(from);
            const z = h.address(h.at);
            if (watched) h.changedIn(a, z, more) else {
                // made since the last look, so all of it may have changed. One that blocks
                // still come from will change again
                var i = from;
                while (i < h.at) : (i += 1) {
                    const c = h.table[i].?;
                    if (more and (c.class == large or h.open[c.class] != c)) {
                        if (h.watch.begin(h.address(i), h.address(i + 1))) {
                            // a large one is only then watched when all of it is
                            if (i + 1 == ((c.base - h.base) >> chunk_shift) + c.places()) c.watched = true;
                        } else h.broken = true;
                    }
                    h.again(h.address(i), h.address(i + 1));
                }
            }
        }
    }

    fn changedIn(h: *Heap, from: usize, to: usize, more: bool) void {
        var ranges: [512]system.Watch.Range = undefined;
        var at = from;
        while (true) {
            const found = h.watch.written(&at, to, more, &ranges) orelse {
                h.broken = true;
                return;
            };
            if (found.len == 0) return;
            for (found) |r| h.again(@intCast(r.start), @intCast(r.end));
        }
    }

    /// Note down the marked blocks in a range, as far as they are in it.
    fn again(h: *Heap, from: usize, to: usize) void {
        var p = from;
        while (p < to) {
            const place = (p - h.base) >> chunk_shift;
            const upto = @min(to, h.address(place + 1));
            defer p = upto;
            const c = h.table[place] orelse continue;
            if (c.epoch != h.epoch or c.live == 0) continue;
            if (c.class == large) {
                const last = @min(upto, c.base + c.len);
                if (last > p) h.changedBlock(p, last - p);
                continue;
            }
            const last = @min(c.count, (upto - c.base + c.slot - 1) / c.slot);
            // the marked ones among them, 64 at a time
            var i = (p - c.base) / c.slot;
            while (i < last) : (i += 1) {
                const set = c.mark.masks[i / 64] >> @intCast(i % 64);
                if (set == 0) {
                    i |= 63;
                    continue;
                }
                i += @ctz(set);
                if (i >= last) break;
                const lo = @max(p, c.base + i * c.slot);
                h.changedBlock(lo, @min(upto, c.base + (i + 1) * c.slot) - lo);
            }
        }
    }
    fn changedBlock(h: *Heap, at: usize, len: usize) void {
        h.changed += len;
        h.look(at, len);
    }

    /// Mark what is left, and free the rest.
    pub noinline fn finish(h: *Heap, roots: []const []const u8, other: ?Other) void {
        var regs: system.Registers = @splat(0);
        system.registers(&regs);
        std.debug.assert(h.phase == .ready);
        if (h.broken) h.unmark() else {
            h.at = 0;
            while (h.at < h.top) h.roundSome(false);
        }
        // it may have gone wrong only now
        if (h.broken) h.unmark();
        h.scanRoots(roots, &regs, other);
        h.traceAll();
        if (h.how == .check) h.compare(roots, &regs, other);
        h.settle();
    }

    fn unmark(h: *Heap) void {
        h.todo.deinit();
        h.lost = false;
        for (h.chunks.items) |c| {
            h.ready(c);
            c.mark = .initEmpty();
            c.live = 0;
        }
    }

    /// Mark everything again from the start, and see that nothing it finds was missed.
    fn compare(h: *Heap, roots: []const []const u8, regs: *const system.Registers, other: ?Other) void {
        for (h.chunks.items) |c| h.ready(c);
        const had = os.alloc(Bits, h.chunks.items.len) catch return;
        defer os.free(had);
        for (h.chunks.items, had) |c, *m| m.* = c.mark;
        h.unmark();
        h.scanRoots(roots, regs, other);
        h.traceAll();
        for (h.chunks.items, had) |c, m| {
            if (!c.mark.subsetOf(m)) @panic("marking in turns missed a block");
            c.mark = m;
            c.live = m.count();
        }
    }

    /// Free every block that nothing in `roots` or on the machine stack leads to, in one go.
    pub noinline fn collect(h: *Heap, roots: []const []const u8, other: ?Other) void {
        var regs: system.Registers = @splat(0);
        system.registers(&regs);
        if (h.phase == .watching) h.phase = .cleaning;
        if (h.marking()) {
            // what is free is only known once that is done
            h.phase = .ready;
            h.finish(roots, other);
        }
        while (h.phase == .cleaning) h.cleanSome();
        h.start();
        h.scanRoots(roots, &regs, other);
        h.traceAll();
        h.settle();
        while (h.phase == .cleaning) h.cleanSome();
    }

    /// After marking: count what is live, and line the rest up to be swept when wanted or
    /// given back.
    fn settle(h: *Heap) void {
        h.spare = null;
        h.used = 0;
        var kept: usize = 0;
        var spares: usize = 0;
        for (h.chunks.items) |c| {
            // one this collection has not come across has nothing live in it
            const live = if (c.epoch == h.epoch) c.live else 0;
            c.pending = false;
            c.young = false;
            if (c.class == large) {
                if (live == 0) {
                    h.doom(c);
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
                h.used += live * c.slot;
                // where no new blocks come from any more, what is untouched is free too
                if (h.open[c.class] != c) c.begun = c.count;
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
        // more spare chunks than are likely to be wanted go back to the system
        const want = @max(h.used, h.keep) / chunk_len;
        if (spares > want) {
            while (spares > want) : (spares -= 1) {
                const c = h.spare.?;
                h.spare = c.next;
                h.doom(c);
                c.slot = 0;
            }
            kept = 0;
            for (h.chunks.items) |c| if (c.slot != 0) {
                h.chunks.items[kept] = c;
                kept += 1;
            };
            h.chunks.shrinkRetainingCapacity(kept);
        }
        for (h.chunks.items) |c| if (c.pending) {
            c.next = h.unswept[c.class];
            h.unswept[c.class] = c;
        };
        h.settleLimit();
        h.phase = .cleaning;
        h.broken = false;
        h.at = 0;
        h.due = h.used;
    }

    /// `c` goes back to the system, when it is its turn.
    fn doom(h: *Heap, c: *Chunk) void {
        const at = (c.base - h.base) >> chunk_shift;
        @memset(h.table[at .. at + c.places()], null);
        c.next = h.doomed;
        h.doomed = c;
    }

    /// Give some memory back, or if there is none, stop having some writes noticed.
    fn cleanSome(h: *Heap) void {
        if (h.doomed) |c| {
            const all = c.places() << chunk_shift;
            const n = @min(all - h.gone, clean_step);
            system.decommit(c.base + h.gone, n);
            h.gone += n;
            if (h.gone < all) return;
            h.gone = 0;
            h.doomed = c.next;
            h.giveBack((c.base - h.base) >> chunk_shift, c.places());
            os.destroy(c);
            return;
        }
        const to = @min(h.at + end_window, h.top);
        while (h.at < to) {
            const from = h.at;
            while (h.at < to) : (h.at += 1) {
                const c = h.table[h.at] orelse break;
                if (!c.watched) break;
                // one that goes on past here is still to be seen by the next step
                if (h.at + 1 == ((c.base - h.base) >> chunk_shift) + c.places()) c.watched = false;
            }
            if (h.at > from) h.watch.end(h.address(from), h.address(h.at)) else h.at += 1;
        }
        if (h.at >= h.top) h.phase = .idle;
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
            h.collect(&.{std.mem.asBytes(&held)}, null);
            try check(&held, &tags);
        }
    }
    try check(&held, &tags);
}

/// A clock that is always late: every turn does the least it can.
fn late() i128 {
    return 1;
}

test "marking in turns misses nothing the program changes meanwhile" {
    const Node = struct {
        tag: usize,
        to: [5]?*@This() = @splat(null),
        rest: []usize = &.{},
    };
    // small enough that it is at it all the time; `check` marks all again each time
    var h: Heap = .{ .keep = 1 << 20, .how = .check, .floor = 1 << 20 };
    defer h.deinit();
    const a = h.allocator();
    var prng: std.Random.DefaultPrng = .init(11);
    const r = prng.random();

    // the nodes are only held by each other, from here; how many times each phase was seen
    var roots: [200]?*Node = @splat(null);
    var seen: std.EnumArray(Heap.Next, usize) = .initFill(0);
    for (0..60_000) |step| {
        // walk somewhere, checking what is met, and put something new or found there
        var n: ?*Node = roots[r.uintLessThan(usize, roots.len)];
        var last: ?*Node = null;
        for (0..r.uintLessThan(usize, 12)) |_| {
            const x = n orelse break;
            for (x.rest) |w| try std.testing.expectEqual(x.tag, w);
            last = x;
            n = x.to[r.uintLessThan(usize, x.to.len)];
        }
        const new = switch (r.uintLessThan(u8, 8)) {
            0, 1, 2 => blk: {
                const x = try a.create(Node);
                x.* = .{ .tag = step };
                const len: usize = if (r.uintLessThan(u16, 2000) == 0) 60_000 else r.uintLessThan(usize, 40);
                x.rest = try a.alloc(usize, len);
                @memset(x.rest, step);
                break :blk x;
            },
            3 => null,
            // moved: the only reference to it may now be where marking has been already
            else => blk: {
                if (last) |l| for (&l.to) |*t| if (t.* == n) {
                    t.* = null;
                };
                break :blk n orelse continue;
            },
        };
        const from = roots[r.uintLessThan(usize, roots.len)];
        if (from != null and r.boolean()) from.?.to[r.uintLessThan(usize, 5)] = new else roots[r.uintLessThan(usize, roots.len)] = new;
        if (step % 3 != 0) continue;
        // begin the next as soon as one is done
        if (h.phase == .idle) h.limit = 1;
        const what = h.next(false);
        seen.getPtr(what).* += 1;
        switch (what) {
            .nothing => {},
            .turn => h.turn(0, late),
            .begin => h.begin(&.{std.mem.asBytes(&roots)}, null),
            .finish => h.finish(&.{std.mem.asBytes(&roots)}, null),
            .collect => h.collect(&.{std.mem.asBytes(&roots)}, null),
        }
    }
    try std.testing.expect(seen.get(.finish) > 20 or seen.get(.collect) > 20);
}
