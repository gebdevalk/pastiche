//! Keeping the most used values of a compiled body in registers instead of memory.
//!
//! The compiler writes every value to its place: an operand slot at rbx, or a local at
//! rsp. It notes each instruction that does, and leaves room at each call. When a body is
//! finished, the places that gain most are given registers: their instructions are
//! rewritten where they are, to the same length, and the room is filled with what puts
//! the registers away before a call and gets them back after. No jump moves.
const std = @import("std");

/// a place in memory: slot `d` from rbx, or with this bit set, word `d` from rsp
const local_bit: u32 = 1 << 31;

/// r15, r9, r10, r11 and rbp are touched by nothing else; r8, rsi and rdi also hold the
/// arguments of a function of ours, so are free only in a body that calls none
const pool = [_]u4{ 15, 9, 10, 11, 5, 8, 6, 7 };
const always = 5;
/// the room left at a call: enough for every register, at up to 8 bytes each
const room = pool.len * 8;

pub const Site = enum {
    /// get every register from its place
    load,
    /// put away those that are operand slots, which is what a body leaves
    leave,
    /// put them all away, before a call
    store,
};

const Access = struct { at: usize, len: u8, loc: u32 };

pub const Body = struct {
    accesses: std.ArrayList(Access) = .empty,
    sites: std.ArrayList(struct { at: usize, kind: Site, seldom: bool }) = .empty,
    /// each loop: from where it jumps back to, to the jump
    loops: std.ArrayList([2]usize) = .empty,
    /// places that have to stay where they are
    pinned: std.ArrayList(u32) = .empty,
    calls_ours: bool = false,
    /// only a body with a loop in it gains: one without is left as it was written
    on: bool = false,

    pub fn clear(r: *Body, on: bool) void {
        r.on = on;
        r.accesses.clearRetainingCapacity();
        r.sites.clearRetainingCapacity();
        r.loops.clearRetainingCapacity();
        r.pinned.clearRetainingCapacity();
        r.calls_ours = false;
    }

    /// `op` with a four byte offset for word `d` has just been written at `at`.
    pub fn note(r: *Body, a: std.mem.Allocator, at: usize, op: []const u8, d: u32) !void {
        // lea rbx: moving the base, which reads nothing
        if (!r.on or std.mem.eql(u8, op, &.{ 0x48, 0x8d, 0x9b })) return;
        const loc = if (op[op.len - 1] == 0x24) d | local_bit else d;
        if (!movable(op)) return r.pinned.append(a, loc);
        try r.accesses.append(a, .{ .at = at, .len = @intCast(op.len + 4), .loc = loc });
    }

    /// The code from `start` on is taken back.
    pub fn cut(r: *Body, start: usize) void {
        while (r.accesses.items.len != 0 and r.accesses.getLast().at >= start) _ = r.accesses.pop();
    }

    /// Slot `d` is reached in some way that needs it in memory.
    pub fn pin(r: *Body, a: std.mem.Allocator, d: u32) !void {
        try r.pinned.append(a, d);
    }

    pub fn site(r: *Body, a: std.mem.Allocator, out: *std.ArrayList(u8), kind: Site, seldom: bool) !void {
        if (!r.on) return;
        try r.sites.append(a, .{ .at = out.items.len, .kind = kind, .seldom = seldom });
        var empty: [room]u8 = @splat(0x90);
        empty[0] = 0xeb; // jmp over it
        empty[1] = room - 2;
        try out.appendSlice(a, &empty);
    }

    /// Give out the registers, and write what that asks for into the body's code.
    pub fn finish(r: *Body, a: std.mem.Allocator, out: []u8) !void {
        var places: std.AutoArrayHashMapUnmanaged(u32, i64) = .empty;
        // what a register saves, less what keeping it costs at calls
        for (r.accesses.items) |x| {
            const p = try places.getOrPutValue(a, x.loc, 0);
            p.value_ptr.* += r.weight(x.at);
        }
        for (places.keys(), places.values()) |loc, *gain| {
            for (r.sites.items) |s| {
                if (s.seldom or s.kind == .leave and loc & local_bit != 0) continue;
                // twice: a register is no cheaper to put away than it saved
                gain.* -= 2 * r.weight(s.at);
            }
        }
        for (r.pinned.items) |loc| if (places.getPtr(loc)) |gain| {
            gain.* = 0;
        };

        const count: usize = if (r.calls_ours) always else pool.len;
        var held: [pool.len]struct { loc: u32, reg: u4 } = undefined;
        var n: usize = 0;
        while (n < count) : (n += 1) {
            var best: ?usize = null;
            for (places.values(), 0..) |gain, i| {
                if (gain > 0 and (best == null or gain > places.values()[best.?])) best = i;
            }
            const i = best orelse break;
            held[n] = .{ .loc = places.keys()[i], .reg = pool[n] };
            places.values()[i] = 0;
        }

        for (r.accesses.items) |x| for (held[0..n]) |h| {
            if (h.loc == x.loc) rewrite(out[x.at..][0..x.len], h.reg);
        };
        for (r.sites.items) |s| {
            const into = out[s.at..][0..room];
            var at: usize = 0;
            for (held[0..n]) |h| {
                const local = h.loc & local_bit != 0;
                if (s.kind == .leave and local) continue;
                // mov between the register and its place
                into[at] = if (h.reg >= 8) 0x4c else 0x48;
                into[at + 1] = if (s.kind == .load) 0x8b else 0x89;
                const reg: u8 = @as(u8, h.reg & 7) << 3;
                at += 2;
                if (local) {
                    into[at] = 0x84 | reg;
                    into[at + 1] = 0x24;
                    at += 2;
                } else {
                    into[at] = 0x83 | reg;
                    at += 1;
                }
                std.mem.writeInt(u32, into[at..][0..4], (h.loc & ~local_bit) * 8, .little);
                at += 4;
            }
            const rest = room - at;
            if (rest >= 2) {
                into[at] = 0xeb;
                into[at + 1] = @intCast(rest - 2);
            } else if (rest == 1) into[at] = 0x90;
        }
    }

    /// an instruction in a loop counts for more, and in a loop in a loop for more again
    fn weight(r: *const Body, at: usize) i64 {
        var w: i64 = 1;
        var deep: u32 = 0;
        for (r.loops.items, 0..) |l, i| {
            if (at < l[0] or at >= l[1]) continue;
            // two jumps back to one place are one loop
            const again = for (r.loops.items[0..i]) |other| {
                if (other[0] == l[0] and at < other[1]) break true;
            } else false;
            if (!again and deep < 3) {
                deep += 1;
                w *= 10;
            }
        }
        return w;
    }
};

/// Can the instruction take a register where it takes a place in memory?
fn movable(op: []const u8) bool {
    if (op[0] == 0x48) return switch (op[1]) {
        0x8b, 0x89, 0x03, 0x2b, 0x3b, 0x23, 0x0b, 0x63 => true,
        0x0f => op[2] == 0xaf, // imul
        else => false,
    };
    if (op[0] != 0xf2) return false;
    if (op[1] == 0x48) return op[2] == 0x0f and op[3] == 0x2a; // cvtsi2sd
    return op[1] == 0x0f and (op[2] == 0x10 or op[2] == 0x11); // movsd
}

/// The same instruction with register `reg` for its memory, and no shorter.
fn rewrite(code: []u8, reg: u4) void {
    const opcode = code.len - 4;
    const sib = code[opcode - 1] == 0x24;
    const modrm = code[opcode - 1 - @intFromBool(sib)];
    const direct: u8 = 0xc0 | (modrm & 0x38) | (reg & 7);
    const rex: u8 = 0x48 | @as(u8, @intFromBool(reg >= 8));
    var new: [8]u8 = undefined;
    var n: usize = 0;
    if (code[0] == 0x48) {
        new[0] = rex;
        new[1] = code[1];
        n = 2;
        if (code[1] == 0x0f) {
            new[2] = code[2];
            n = 3;
        }
    } else if (code[1] == 0x48) { // cvtsi2sd
        new[0..4].* = .{ 0xf2, rex, 0x0f, 0x2a };
        n = 4;
    } else { // movsd becomes movq
        new[0..4].* = .{ 0x66, rex, 0x0f, if (code[2] == 0x10) 0x6e else 0x7e };
        n = 4;
    }
    new[n] = direct;
    n += 1;
    @memcpy(code[0..n], new[0..n]);
    pad(code[n..]);
}

/// Instructions that do nothing, as few as will fill the room.
fn pad(into: []u8) void {
    const nops = [_][]const u8{
        &.{0x90},
        &.{ 0x66, 0x90 },
        &.{ 0x0f, 0x1f, 0x00 },
        &.{ 0x0f, 0x1f, 0x40, 0x00 },
        &.{ 0x0f, 0x1f, 0x44, 0x00, 0x00 },
        &.{ 0x66, 0x0f, 0x1f, 0x44, 0x00, 0x00 },
    };
    var rest = into;
    while (rest.len != 0) {
        const n = @min(rest.len, nops.len);
        @memcpy(rest[0..n], nops[n - 1]);
        rest = rest[n..];
    }
}
