//! Data lists, `'[ ... ]`. What is inside is read, not run: numbers, ratios,
//! keywords, strings, nil, true and false, `./.` (the value before again) and lists
//! inside: `'[ ]` or `[ ]` a vector, `( )` a list. Each time it is reached it makes a
//! vector, which, as every vector, never changes.
const std = @import("std");
const vm_mod = @import("vm.zig");
const rational = @import("rational.zig");
const Token = @import("lexer.zig").Token;
const Vm = vm_mod.Vm;
const Value = vm_mod.Value;
const Error = vm_mod.Error;

pub const State = struct {
    /// what closes each open list, `]` or `)`
    open: std.ArrayList(u8) = .empty,
    /// the last value of the innermost list, for `./.`
    last: ?Value = null,
};

fn emitWord(vm: *Vm, name: []const u8) Error!void {
    try vm.emit(.{ .call = vm.kernel.words.get(name).? });
}

fn emitValue(vm: *Vm, v: Value) Error!void {
    vm.data.last = v;
    try vm.emit(.{ .push = v });
}

/// `'[`
pub fn open(vm: *Vm) Error!void {
    vm.data = .{ .open = vm.data.open };
    try nest(vm, ']');
}

fn nest(vm: *Vm, closer: u8) Error!void {
    try vm.data.open.append(vm.a, closer);
    vm.data.last = null;
    try emitWord(vm, "mark");
}

fn close(vm: *Vm, closer: u8) Error!void {
    if (vm.data.open.pop().? != closer) return error.Syntax;
    vm.data.last = null;
    try emitWord(vm, if (closer == ')') "mark>list" else "mark>vec");
}

/// One token read while a list is open.
pub fn feed(vm: *Vm, tok: Token) Error!void {
    var w = switch (tok) {
        .string => |s| return emitValue(vm, .{ .str = s }),
        .word => |x| x,
    };
    vm.err_token = w;
    if (std.mem.eql(u8, w, "\\")) return (vm.lex orelse return error.Syntax).skipLine();
    while (w.len > 0 and w[0] == '(') : (w = w[1..]) try nest(vm, ')');
    if (w.len == 0) return;
    if (std.mem.eql(u8, w, "'[") or std.mem.eql(u8, w, "[")) return nest(vm, ']');
    if (std.mem.eql(u8, w, "]")) return close(vm, ']');
    if (std.mem.eql(u8, w, ")")) return close(vm, ')');
    if (std.mem.eql(u8, w, "nil")) return emitValue(vm, .nil);
    if (std.mem.eql(u8, w, "true")) return emitValue(vm, .{ .boolean = true });
    if (std.mem.eql(u8, w, "false")) return emitValue(vm, .{ .boolean = false });
    if (std.mem.eql(u8, w, "./.")) return emitValue(vm, vm.data.last orelse return error.Syntax);
    if (w.len > 1 and w[0] == ':') return emitValue(vm, .{ .kw = try vm.intern(w[1..]) });
    if (w.len > 6 and std.mem.startsWith(u8, w, "error.")) return emitValue(vm, .{ .@"error" = try vm.intern(w[6..]) });
    if (std.fmt.parseInt(i64, w, 10)) |n| return emitValue(vm, .{ .int = n }) else |_| {}
    if (rational.decimal(w)) |x| return emitValue(vm, .{ .float = x });
    if (rational.parse(w)) |f| return emitValue(vm, .{ .rat = try rational.make(f.n, f.d) });
    return error.UnknownWord;
}
