//! Watching a program run: `profile` says where the time went, `debug` and `break` stop
//! it between words. The run loop asks only when one of them is on (`vm.watch`).
const std = @import("std");
const Io = std.Io;
const vm_mod = @import("vm.zig");
const prims = @import("prims.zig");
const Vm = vm_mod.Vm;
const Value = vm_mod.Value;
const Word = vm_mod.Word;
const Code = vm_mod.Code;
const Op = vm_mod.Op;
const Error = vm_mod.Error;

const gpa = std.heap.page_allocator;

const Row = struct { calls: u64 = 0, ns: i128 = 0 };

const Profile = struct {
    rows: std.StringArrayHashMapUnmanaged(Row) = .empty,
    /// whose time is running, and since when
    current: []const u8 = "",
    since: i128,

    fn row(p: *Profile, name: []const u8) ?*Row {
        const entry = p.rows.getOrPut(gpa, name) catch return null;
        if (!entry.found_existing) entry.value_ptr.* = .{};
        return entry.value_ptr;
    }

    fn turnTo(p: *Profile, name: []const u8) void {
        const now = prims.nowNs();
        if (p.row(p.current)) |r| r.ns += now - p.since;
        p.current = name;
        p.since = now;
    }
};

pub const Watch = struct {
    profile: ?*Profile = null,
    /// stop before the next op
    stepping: bool = false,
    /// when stepping over a word: only stop again this far out
    depth: ?usize = null,
    breaks: std.AutoHashMapUnmanaged(*const Word, void) = .empty,

    fn idle(w: *const Watch) bool {
        return w.profile == null and !w.stepping and w.breaks.count() == 0;
    }

    /// A body is about to go on.
    pub fn enter(w: *Watch, code: *const Code) void {
        if (w.profile) |p| p.turnTo(nameOf(code));
    }

    /// Before the op at `at` of `code`.
    pub fn before(w: *Watch, vm: *Vm, code: *const Code, at: usize) Error!void {
        const op = code.ops[at];
        if (op == .call and w.breaks.contains(op.call)) {
            w.stepping = true;
            w.depth = null;
        }
        if (w.stepping and (w.depth == null or vm.frames.items.len <= w.depth.?)) try w.stop(vm, code, at);
        if (w.profile) |p| if (op == .call) {
            if (p.row(op.call.name)) |r| r.calls += 1;
            if (op.call.impl == .prim) p.turnTo(op.call.name);
        };
    }

    /// A primitive has returned to `code`.
    pub fn after(w: *Watch, code: *const Code) void {
        if (w.profile) |p| p.turnTo(nameOf(code));
    }

    fn stop(w: *Watch, vm: *Vm, code: *const Code, at: usize) Error!void {
        const out = vm.console orelse vm.out;
        // what the program has printed so far comes first
        if (vm.capture) |c| {
            try out.writeAll(c.written());
            c.clearRetainingCapacity();
        }
        try out.print("\nstack:", .{});
        for (vm.stack.items[vm.stack.items.len -| 8..]) |v| {
            try out.writeByte(' ');
            try vm_mod.writeValue(out, v, true);
        }
        try out.print("\nin {s}", .{nameOf(code)});
        if (code.file.len > 0 and at < code.lines.len) try out.print(" ({s}:{d})", .{ code.file, code.lines[at] });
        try out.writeAll(", next: ");
        switch (code.ops[at]) {
            .push => |v| try vm_mod.writeValue(out, v, true),
            .call => |word| try out.writeAll(word.name),
            .@"try" => try out.writeAll("try"),
            .local_get => try out.writeAll("(read a local)"),
            .local_set => try out.writeAll("(set a local)"),
            .match => try out.writeAll("match"),
            .jump => try out.writeAll("(go to the end of the block)"),
            .branch => try out.writeAll("(take a flag)"),
            .loop_top => try out.writeAll("while"),
            .back => try out.writeAll("(test again)"),
            .for_start => try out.writeAll("for"),
            .for_next => try out.writeAll("(next index)"),
            .for_back => try out.writeAll("(step the index)"),
        }
        while (true) {
            try out.writeAll("\ndebug> ");
            try out.flush();
            const typed = try prims.readRawLine(vm.input, vm.a) orelse "c";
            const command = std.mem.trim(u8, typed, " \t\r");
            if (command.len == 0 or std.mem.eql(u8, command, "s")) {
                w.depth = null;
            } else if (std.mem.eql(u8, command, "n")) {
                // the last call of a body drops its frame first
                const tail = at + 1 == code.ops.len;
                w.depth = vm.frames.items.len -| @intFromBool(tail);
            } else if (std.mem.eql(u8, command, "c")) {
                w.stepping = false;
            } else if (std.mem.eql(u8, command, "q")) {
                w.stepping = false;
                vm.err_token = "debug: stopped";
                return error.Failed;
            } else {
                try out.writeAll("enter or s: one step   n: over a word   c: go on   q: stop");
                continue;
            }
            return;
        }
    }
};

fn nameOf(code: *const Code) []const u8 {
    return if (code.name.len > 0) code.name else "(top)";
}

fn watching(vm: *Vm) Error!*Watch {
    if (vm.watch) |w| return w;
    const w = try vm.a.create(Watch);
    w.* = .{};
    vm.watch = w;
    return w;
}

fn rest(vm: *Vm) void {
    if (vm.watch) |w| if (w.idle()) {
        vm.watch = null;
    };
}

/// ( quot -- )  run it, then say for each word how often it ran and how long in itself
fn profileP(vm: *Vm) Error!void {
    const q = try vm.popQuot();
    const w = try watching(vm);
    if (w.profile != null) {
        vm.err_token = "profile inside profile";
        return error.Failed;
    }
    var p: Profile = .{ .since = prims.nowNs() };
    defer p.rows.deinit(gpa);
    w.profile = &p;
    {
        defer {
            w.profile = null;
            rest(vm);
        }
        try vm.apply(q);
        p.turnTo("");
    }
    const Sorted = struct {
        name: []const u8,
        row: Row,
        fn longer(_: void, a: @This(), b: @This()) bool {
            return a.row.ns > b.row.ns;
        }
    };
    var rows: std.ArrayList(Sorted) = .empty;
    defer rows.deinit(gpa);
    var total: i128 = 0;
    for (p.rows.keys(), p.rows.values()) |name, row| {
        if (name.len == 0) continue;
        total += row.ns;
        try rows.append(gpa, .{ .name = name, .row = row });
    }
    std.mem.sort(Sorted, rows.items, {}, Sorted.longer);
    try vm.out.print("{s:>10} {s:>10} {s:>6}  {s}\n", .{ "calls", "ms", "%", "word" });
    for (rows.items[0..@min(rows.items.len, 20)]) |r| {
        const ns: f64 = @floatFromInt(r.row.ns);
        const share = if (total > 0) 100 * ns / @as(f64, @floatFromInt(total)) else 0;
        try vm.out.print("{d:>10} {d:>10.3} {d:>6.1}  {s}\n", .{ r.row.calls, ns / std.time.ns_per_ms, share, r.name });
    }
}

/// ( quot -- )  run it a step at a time
fn debugP(vm: *Vm) Error!void {
    const q = try vm.popQuot();
    const w = try watching(vm);
    w.stepping = true;
    w.depth = null;
    defer {
        w.stepping = false;
        rest(vm);
    }
    try vm.apply(q);
}

fn named(vm: *Vm) Error!*const Word {
    const name = try vm.nextWordToken();
    return vm.lookup(name) orelse {
        vm.err_token = name;
        return error.UnknownWord;
    };
}

/// `break name`: stop before every call of it
fn breakP(vm: *Vm) Error!void {
    const word = try named(vm);
    try (try watching(vm)).breaks.put(vm.a, word, {});
}

/// `unbreak name`
fn unbreakP(vm: *Vm) Error!void {
    const word = try named(vm);
    if (vm.watch) |w| _ = w.breaks.remove(word);
    rest(vm);
}

pub const Entry = struct { []const u8, *const fn (*Vm) Error!void };
pub const words = [_]Entry{ .{ "profile", profileP }, .{ "debug", debugP } };
pub const immediates = [_]Entry{ .{ "break", breakP }, .{ "unbreak", unbreakP } };
