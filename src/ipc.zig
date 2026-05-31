//! IPC over a Unix socket — a tiny line-based text protocol. The CLI client
//! sends one request line (`status`, `pause N`, `resume`, `nudge D`); the daemon
//! replies with one or more lines and closes the connection.
//!
//! Zig 0.16 removed the socket wrappers from std.posix, so this uses the raw
//! std.os.linux socket syscalls (return usize, -errno on failure). The listener
//! fd is owned by the reactor's epoll loop; request parsing/replies live there.

const std = @import("std");
const linux = std.os.linux;
const posix = std.posix;

const socket_name = "asahi-brightness-zig.sock";

/// `<XDG_RUNTIME_DIR or /tmp>/asahi-brightness-zig.sock`, NUL-terminated.
pub fn socketPath(allocator: std.mem.Allocator, runtime_dir: ?[]const u8) ![:0]const u8 {
    return std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ runtime_dir orelse "/tmp", socket_name }, 0);
}

fn expectOk(rc: usize) !void {
    if (@as(isize, @bitCast(rc)) < 0) return error.SyscallFailed;
}

fn sysFd(rc: usize) !posix.fd_t {
    try expectOk(rc);
    return @intCast(rc);
}

fn makeAddr(path: []const u8) !linux.sockaddr.un {
    var addr = linux.sockaddr.un{ .path = [_]u8{0} ** 108 };
    if (path.len >= addr.path.len) return error.PathTooLong;
    @memcpy(addr.path[0..path.len], path);
    return addr;
}

fn addrLen(path: []const u8) linux.socklen_t {
    // sa_family_t (u16) + path bytes + trailing NUL.
    return @intCast(@offsetOf(linux.sockaddr.un, "path") + path.len + 1);
}

/// Server: create + bind + listen a nonblocking unix socket; returns the
/// listener fd for the epoll loop. Unlinks any stale socket file first.
pub fn bindListener(path: [:0]const u8) !posix.fd_t {
    _ = linux.unlink(path.ptr); // ignore result (may not exist)
    const fd = try sysFd(linux.socket(
        linux.AF.UNIX,
        linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK,
        0,
    ));
    var addr = try makeAddr(path);
    try expectOk(linux.bind(fd, @ptrCast(&addr), addrLen(path)));
    try expectOk(linux.listen(fd, 16));
    return fd;
}

/// Client: connect, send `request\n`, read the reply into `reply_buffer`.
pub fn query(path: [:0]const u8, request: []const u8, reply_buffer: []u8) ![]const u8 {
    const fd = try sysFd(linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0));
    defer _ = linux.close(fd);

    var addr = try makeAddr(path);
    try expectOk(linux.connect(fd, @ptrCast(&addr), addrLen(path)));
    try writeAll(fd, request);
    try writeAll(fd, "\n");

    const count = try posix.read(fd, reply_buffer);
    return reply_buffer[0..count];
}

pub fn writeAll(fd: posix.fd_t, bytes: []const u8) !void {
    var written: usize = 0;
    while (written < bytes.len) {
        const rc = linux.write(fd, bytes.ptr + written, bytes.len - written);
        if (@as(isize, @bitCast(rc)) <= 0) return error.WriteFailed;
        written += @intCast(rc);
    }
}

pub fn close(fd: posix.fd_t) void {
    _ = linux.close(fd);
}
