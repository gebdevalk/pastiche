//! What the heap needs from the system and the processor, kept apart so that the rest of
//! the collector is the same everywhere: room for addresses, memory for it, where the
//! machine stack ends, the registers, and which pages were written to.
//!
//! The last is a help, and not every system gives it: without it the collector marks
//! everything in one pause (heap.zig).
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;

pub const page = std.heap.page_size_min;
const windows = builtin.os.tag == .windows;
const on_linux = builtin.os.tag == .linux;

// ---- memory ----

/// MADV_POPULATE_WRITE, since Linux 5.14
const populate_write = 23;

const win = struct {
    const commit = 0x1000;
    const reserve = 0x2000;
    const decommit = 0x4000;
    const release = 0x8000;
    const no_access = 0x01;
    const read_write = 0x04;
    extern "kernel32" fn VirtualAlloc(at: ?*anyopaque, len: usize, kind: u32, protect: u32) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn VirtualFree(at: *anyopaque, len: usize, kind: u32) callconv(.winapi) i32;
    extern "kernel32" fn GetCurrentThreadStackLimits(low: *usize, high: *usize) callconv(.winapi) void;
};

fn slice(at: usize, len: usize) []align(page) u8 {
    return @as([*]align(page) u8, @ptrFromInt(at))[0..len];
}

/// Addresses for `len` bytes that take no memory until they are written to, or on Windows
/// until `commit`.
pub fn reserve(len: usize) ?usize {
    if (windows) return @intFromPtr(win.VirtualAlloc(null, len, win.reserve, win.no_access) orelse return null);
    var flags: std.posix.MAP = .{ .TYPE = .PRIVATE, .ANONYMOUS = true };
    if (@hasField(std.posix.MAP, "NORESERVE")) flags.NORESERVE = true;
    const m = std.posix.mmap(null, len, .{ .READ = true, .WRITE = true }, flags, -1, 0) catch return null;
    // the pages written to are told one by one, and splitting a huge one takes long
    if (on_linux) _ = linux.madvise(m.ptr, m.len, linux.MADV.NOHUGEPAGE);
    return @intFromPtr(m.ptr);
}

/// The same, to be used at once: a table of which most will never be.
pub fn zeroed(len: usize) ?usize {
    const at = reserve(len) orelse return null;
    if (windows and !commit(at, len)) {
        unreserve(at, len);
        return null;
    }
    return at;
}

pub fn unreserve(at: usize, len: usize) void {
    if (windows) {
        _ = win.VirtualFree(@ptrFromInt(at), 0, win.release);
    } else std.posix.munmap(slice(at, len));
}

/// Memory for a part of what was reserved, all zero. The pages at once where that can be: a
/// fault for each would cost more than the work done in them.
pub fn commit(at: usize, len: usize) bool {
    if (windows) return win.VirtualAlloc(@ptrFromInt(at), len, win.commit, win.read_write) != null;
    if (on_linux) return switch (linux.errno(linux.madvise(@ptrFromInt(at), len, populate_write))) {
        .NOMEM => false,
        // an older one does not know it, and they come as they are touched
        else => true,
    };
    return true;
}

/// Give that memory back, and keep the addresses.
pub fn decommit(at: usize, len: usize) void {
    if (windows) {
        _ = win.VirtualFree(@ptrFromInt(at), len, win.decommit);
    } else if (on_linux) {
        _ = linux.madvise(@ptrFromInt(at), len, linux.MADV.DONTNEED);
    } else {
        var flags: std.posix.MAP = .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .FIXED = true };
        if (@hasField(std.posix.MAP, "NORESERVE")) flags.NORESERVE = true;
        _ = std.posix.mmap(@ptrFromInt(at), len, .{ .READ = true, .WRITE = true }, flags, -1, 0) catch {
            @memset(slice(at, len), 0);
        };
    }
}

// ---- the machine stack ----

/// where that of this thread began, which stays the same; asking can take long
threadlocal var stack_end: usize = 0;

pub fn stackEnd() usize {
    if (stack_end == 0) stack_end = findStackEnd();
    return stack_end;
}

fn findStackEnd() usize {
    if (windows) {
        var low: usize = 0;
        var high: usize = 0;
        win.GetCurrentThreadStackLimits(&low, &high);
        return high;
    }
    const c = struct {
        extern "c" fn pthread_self() usize;
        extern "c" fn pthread_get_stackaddr_np(thread: usize) usize;
        extern "c" fn pthread_getattr_np(thread: usize, attr: *anyopaque) c_int;
        extern "c" fn pthread_attr_get_np(thread: usize, attr: *anyopaque) c_int;
        extern "c" fn pthread_attr_init(attr: *anyopaque) c_int;
        extern "c" fn pthread_attr_getstack(attr: *const anyopaque, addr: *usize, size: *usize) c_int;
        extern "c" fn pthread_attr_destroy(attr: *anyopaque) c_int;
    };
    if (comptime builtin.os.tag.isDarwin()) return c.pthread_get_stackaddr_np(c.pthread_self());
    var attr: [128]u8 align(16) = undefined;
    var low: usize = 0;
    var size: usize = 0;
    const got = switch (builtin.os.tag) {
        .linux => c.pthread_getattr_np(c.pthread_self(), &attr),
        .freebsd, .dragonfly => if (c.pthread_attr_init(&attr) != 0) 1 else c.pthread_attr_get_np(c.pthread_self(), &attr),
        else => @compileError("say here where the machine stack ends on this system"),
    };
    if (got != 0) @panic("the stack cannot be found");
    defer _ = c.pthread_attr_destroy(&attr);
    if (c.pthread_attr_getstack(&attr, &low, &size) != 0) @panic("the stack cannot be found");
    return low + size;
}

/// The registers a function must leave as it found them. The others were put on the stack
/// by whoever called.
pub const Registers = [24]usize;
pub inline fn registers(into: *Registers) void {
    const move, const names = switch (builtin.cpu.arch) {
        .x86_64 => .{ "movq %%{s}, %[to]", .{ "rbx", "rbp", "r12", "r13", "r14", "r15", "rsi", "rdi" } },
        // the last eight can hold references too
        .aarch64 => .{ "{s}", .{
            "mov %[to], x19",  "mov %[to], x20",  "mov %[to], x21",  "mov %[to], x22",
            "mov %[to], x23",  "mov %[to], x24",  "mov %[to], x25",  "mov %[to], x26",
            "mov %[to], x27",  "mov %[to], x28",  "mov %[to], x29",  "fmov %[to], d8",
            "fmov %[to], d9",  "fmov %[to], d10", "fmov %[to], d11", "fmov %[to], d12",
            "fmov %[to], d13", "fmov %[to], d14", "fmov %[to], d15",
        } },
        .riscv64 => .{ "mv %[to], {s}", .{ "s0", "s1", "s2", "s3", "s4", "s5", "s6", "s7", "s8", "s9", "s10", "s11" } },
        else => @compileError("say here which registers a function must keep on this processor"),
    };
    inline for (names, 0..) |name, i| {
        const at = comptime std.mem.indexOf(u8, move, "{s}").?;
        into[i] = asm volatile (move[0..at] ++ name ++ move[at + 3 ..]
            : [to] "=r" (-> usize),
        );
    }
}

// ---- pages written to ----

/// Finds out which pages were written to, by asking the system. For now that is Linux 6.7
/// or later, where it is allowed. Windows has the same under the name of write watch.
pub const Watch = struct {
    uffd: i32 = -1,
    pagemap: i32 = -1,
    tried: bool = false,

    pub const Range = extern struct { start: u64, end: u64, categories: u64 = 0 };

    const Api = extern struct { api: u64, features: u64, ioctls: u64 = 0 };
    const Register = extern struct { start: u64, len: u64, mode: u64, ioctls: u64 = 0 };
    const Protect = extern struct { start: u64, len: u64, mode: u64 };
    const Scan = extern struct {
        size: u64 = @sizeOf(Scan),
        flags: u64,
        start: u64,
        end: u64,
        walk_end: u64 = 0,
        vec: u64 = 0,
        vec_len: u64 = 0,
        max_pages: u64 = 0,
        category_inverted: u64 = 0,
        category_mask: u64 = 0,
        category_anyof_mask: u64 = 0,
        return_mask: u64 = 0,
    };
    const is_written = 1 << 1;
    const scan_protect = 1 << 0;
    const scan_check = 1 << 1;

    fn iowr(kind: u32, number: u32, size: u32) u32 {
        return 3 << 30 | size << 16 | kind << 8 | number;
    }
    const uffdio_api = iowr(0xAA, 0x3F, @sizeOf(Api));
    const uffdio_register = iowr(0xAA, 0x00, @sizeOf(Register));
    const uffdio_protect = iowr(0xAA, 0x06, @sizeOf(Protect));
    const pagemap_scan = iowr('f', 16, @sizeOf(Scan));

    fn control(fd: i32, request: u32, arg: *anyopaque) ?usize {
        const r = linux.ioctl(fd, request, @intFromPtr(arg));
        return if (linux.errno(r) == .SUCCESS) r else null;
    }

    /// Can what is written to in this range be found out? Asked of the system once.
    pub fn open(w: *Watch, at: usize, len: usize) bool {
        if (!on_linux) return false;
        if (w.tried) return w.pagemap >= 0;
        w.tried = true;
        const user_mode_only = 1;
        const cloexec = 0o2000000;
        const fd = linux.syscall1(.userfaultfd, user_mode_only | cloexec);
        if (linux.errno(fd) != .SUCCESS) return false;
        w.uffd = @intCast(fd);
        // WP_ASYNC: a write goes on by itself; and WP_UNPOPULATED, which it needs
        var api: Api = .{ .api = 0xAA, .features = 1 << 15 | 1 << 13 };
        var reg: Register = .{ .start = at, .len = len, .mode = 1 << 1 };
        if (control(w.uffd, uffdio_api, &api) != null and control(w.uffd, uffdio_register, &reg) != null) {
            const map = linux.open("/proc/self/pagemap", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
            if (linux.errno(map) == .SUCCESS) {
                w.pagemap = @intCast(map);
                if (w.begin(at, at + page)) return true;
            }
        }
        w.close();
        return false;
    }

    pub fn close(w: *Watch) void {
        if (!on_linux) return;
        for ([_]*i32{ &w.uffd, &w.pagemap }) |fd| if (fd.* >= 0) {
            _ = linux.close(fd.*);
            fd.* = -1;
        };
    }

    /// From now on, notice what is written to between these addresses.
    pub fn begin(w: *const Watch, from: usize, to: usize) bool {
        if (!on_linux) return false;
        var s: Scan = .{ .flags = scan_protect | scan_check, .start = from, .end = to, .category_mask = is_written };
        return control(w.pagemap, pagemap_scan, &s) != null;
    }

    /// Leave them alone again: until then the first write to a page takes longer.
    pub fn end(w: *const Watch, from: usize, to: usize) void {
        if (!on_linux) return;
        var p: Protect = .{ .start = from, .len = to - from, .mode = 0 };
        _ = control(w.uffd, uffdio_protect, &p);
    }

    /// The next pages written to from `at.*` on, which moves along; none at the end. With
    /// `again` they are noticed anew when written to after this. Null if it went wrong.
    pub fn written(w: *const Watch, at: *usize, to: usize, again: bool, into: []Range) ?[]const Range {
        if (!on_linux) return null;
        while (at.* < to) {
            var s: Scan = .{
                .flags = if (again) scan_protect | scan_check else scan_check,
                .start = at.*,
                .end = to,
                .vec = @intFromPtr(into.ptr),
                .vec_len = into.len,
                .category_mask = is_written,
                .return_mask = is_written,
            };
            const n = control(w.pagemap, pagemap_scan, &s) orelse return null;
            if (s.walk_end <= at.*) return null;
            at.* = s.walk_end;
            if (n > 0) return into[0..n];
        }
        return into[0..0];
    }
};

test "pages written to are found" {
    const len = 1 << 20;
    const at = reserve(len).?;
    defer unreserve(at, len);
    try std.testing.expect(commit(at, len));
    var w: Watch = .{};
    defer w.close();
    if (!w.open(at, len)) return error.SkipZigTest;
    const bytes = slice(at, len);
    @memset(bytes, 1);
    try std.testing.expect(w.begin(at, at + len));
    bytes[5 * page + 7] = 2;
    bytes[40 * page] = 3;
    var ranges: [4]Watch.Range = undefined;
    var from = at;
    const found = w.written(&from, at + len, true, &ranges).?;
    try std.testing.expectEqual(2, found.len);
    try std.testing.expectEqual(at + 5 * page, found[0].start);
    try std.testing.expectEqual(at + 41 * page, found[1].end);
    from = at;
    try std.testing.expectEqual(0, w.written(&from, at + len, true, &ranges).?.len);
    w.end(at, at + len);
    decommit(at, len);
    try std.testing.expectEqual(0, bytes[5 * page + 7]);
}
