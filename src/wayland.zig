//! Minimal hand-rolled Wayland client for ext-idle-notify-v1 — just enough to
//! learn when the seat goes idle / resumes. No libwayland, no zig-wayland: the
//! compositor connection is a plain unix socket, so it drops straight into the
//! reactor's epoll loop as one more fd.
//!
//! Wire format: each message is [object_id: u32][ (size: u16) << 16 | opcode ]
//! followed by args; size includes the 8-byte header; strings are
//! [len incl NUL: u32][bytes][NUL][pad to 4]. Integers are host byte order.
//!
//! Flow: connect → wl_display.get_registry → on each wl_registry.global, bind
//! wl_seat + ext_idle_notifier_v1 → ext_idle_notifier_v1.get_idle_notification
//! → ext_idle_notification_v1 sends idled (0) / resumed (1).

const std = @import("std");
const linux = std.os.linux;
const posix = std.posix;

const display_id: u32 = 1;
const registry_id: u32 = 2;

const wl_display_get_registry: u16 = 1;
const wl_display_error: u16 = 0;
const wl_registry_bind: u16 = 0;
const wl_registry_global: u16 = 0;
const notifier_get_idle_notification: u16 = 1;
const notification_idled: u16 = 0;
const notification_resumed: u16 = 1;

pub const Idle = struct {
    fd: posix.fd_t,
    timeout_ms: u32,
    next_id: u32 = registry_id, // allocId pre-increments → first id is 3
    seat_id: u32 = 0,
    notifier_id: u32 = 0,
    notification_id: u32 = 0,
    is_idle: bool = false,
    changed: bool = false, // set when is_idle flips; reactor consumes via takeChange
    buffer: [8192]u8 = undefined,
    buffered: usize = 0,

    pub fn connect(socket_path: [:0]const u8, timeout_ms: u32) !Idle {
        const fd = try sysFd(linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0));
        errdefer _ = linux.close(fd);

        var addr = linux.sockaddr.un{ .path = [_]u8{0} ** 108 };
        if (socket_path.len >= addr.path.len) return error.PathTooLong;
        @memcpy(addr.path[0..socket_path.len], socket_path);
        const len: linux.socklen_t = @intCast(@offsetOf(linux.sockaddr.un, "path") + socket_path.len + 1);
        try expectOk(linux.connect(fd, @ptrCast(&addr), len));

        var self = Idle{ .fd = fd, .timeout_ms = timeout_ms };
        var body: [4]u8 = undefined;
        putU32(&body, registry_id); // wl_display.get_registry(new_id = registry)
        try self.send(display_id, wl_display_get_registry, &body);
        return self;
    }

    fn allocId(self: *Idle) u32 {
        self.next_id += 1;
        return self.next_id;
    }

    /// Read whatever's available and process complete messages. Call when the
    /// fd is epoll-readable; sets `changed` if the idle state flipped.
    pub fn dispatch(self: *Idle) void {
        const count = posix.read(self.fd, self.buffer[self.buffered..]) catch return;
        if (count == 0) return; // compositor closed the connection
        self.buffered += count;

        var offset: usize = 0;
        while (self.buffered - offset >= 8) {
            const object_id = getU32(self.buffer[offset..]);
            const word2 = getU32(self.buffer[offset + 4 ..]);
            const opcode: u16 = @truncate(word2 & 0xffff);
            const size: usize = word2 >> 16;
            if (size < 8 or self.buffered - offset < size) break; // need more bytes
            self.handle(object_id, opcode, self.buffer[offset + 8 .. offset + size]);
            offset += size;
        }
        if (offset > 0) { // keep the partial tail
            std.mem.copyForwards(u8, self.buffer[0..], self.buffer[offset..self.buffered]);
            self.buffered -= offset;
        }
    }

    /// Returns true (and clears the flag) if idle state changed since last call.
    pub fn takeChange(self: *Idle) bool {
        defer self.changed = false;
        return self.changed;
    }

    fn handle(self: *Idle, object_id: u32, opcode: u16, body: []const u8) void {
        if (object_id == display_id and opcode == wl_display_error) {
            std.debug.print("wayland: server reported a protocol error\n", .{});
        } else if (object_id == registry_id and opcode == wl_registry_global) {
            self.handleGlobal(body);
        } else if (self.notification_id != 0 and object_id == self.notification_id) {
            if (opcode == notification_idled) {
                self.is_idle = true;
                self.changed = true;
            } else if (opcode == notification_resumed) {
                self.is_idle = false;
                self.changed = true;
            }
        }
    }

    fn handleGlobal(self: *Idle, body: []const u8) void {
        if (body.len < 8) return;
        const name = getU32(body[0..]);
        const str_len = getU32(body[4..]); // includes the NUL
        if (8 + str_len > body.len or str_len == 0) return;
        const interface = body[8 .. 8 + str_len - 1]; // drop the NUL
        const version_off = 8 + alignUp4(str_len);
        if (version_off + 4 > body.len) return;
        const version = getU32(body[version_off..]);

        if (std.mem.eql(u8, interface, "wl_seat") and self.seat_id == 0) {
            self.seat_id = self.bind(name, "wl_seat", version);
        } else if (std.mem.eql(u8, interface, "ext_idle_notifier_v1") and self.notifier_id == 0) {
            self.notifier_id = self.bind(name, "ext_idle_notifier_v1", version);
        }
        self.maybeSubscribe();
    }

    fn bind(self: *Idle, name: u32, interface: []const u8, version: u32) u32 {
        const new_id = self.allocId();
        var body: [64]u8 = undefined;
        putU32(body[0..], name);
        var pos: usize = 4;
        pos += putString(body[pos..], interface);
        putU32(body[pos..], version);
        pos += 4;
        putU32(body[pos..], new_id);
        pos += 4;
        self.send(registry_id, wl_registry_bind, body[0..pos]) catch {};
        return new_id;
    }

    fn maybeSubscribe(self: *Idle) void {
        if (self.seat_id == 0 or self.notifier_id == 0 or self.notification_id != 0) return;
        self.notification_id = self.allocId();
        var body: [12]u8 = undefined;
        putU32(body[0..], self.notification_id);
        putU32(body[4..], self.timeout_ms);
        putU32(body[8..], self.seat_id);
        self.send(self.notifier_id, notifier_get_idle_notification, &body) catch {};
    }

    fn send(self: *Idle, object_id: u32, opcode: u16, body: []const u8) !void {
        var header: [8]u8 = undefined;
        const size: u32 = @intCast(8 + body.len);
        putU32(header[0..], object_id);
        putU32(header[4..], (size << 16) | opcode);
        try writeAll(self.fd, &header);
        try writeAll(self.fd, body);
    }
};

// ── wire helpers (host byte order = little-endian on aarch64) ──────────────

fn putU32(buffer: []u8, value: u32) void {
    buffer[0] = @truncate(value);
    buffer[1] = @truncate(value >> 8);
    buffer[2] = @truncate(value >> 16);
    buffer[3] = @truncate(value >> 24);
}

fn getU32(buffer: []const u8) u32 {
    return @as(u32, buffer[0]) |
        (@as(u32, buffer[1]) << 8) |
        (@as(u32, buffer[2]) << 16) |
        (@as(u32, buffer[3]) << 24);
}

fn alignUp4(value: u32) u32 {
    return (value + 3) & ~@as(u32, 3);
}

/// Write a Wayland string: [len incl NUL][bytes][NUL][pad to 4]. Returns bytes written.
fn putString(buffer: []u8, text: []const u8) usize {
    const len: u32 = @intCast(text.len + 1);
    putU32(buffer[0..], len);
    @memcpy(buffer[4 .. 4 + text.len], text);
    const total = 4 + alignUp4(len);
    var index: usize = 4 + text.len;
    while (index < total) : (index += 1) buffer[index] = 0; // NUL + padding
    return total;
}

fn writeAll(fd: posix.fd_t, bytes: []const u8) !void {
    var written: usize = 0;
    while (written < bytes.len) {
        const rc = linux.write(fd, bytes.ptr + written, bytes.len - written);
        if (@as(isize, @bitCast(rc)) <= 0) return error.WriteFailed;
        written += @intCast(rc);
    }
}

fn expectOk(rc: usize) !void {
    if (@as(isize, @bitCast(rc)) < 0) return error.SyscallFailed;
}

fn sysFd(rc: usize) !posix.fd_t {
    try expectOk(rc);
    return @intCast(rc);
}

test "wire string padding" {
    var buffer: [32]u8 = undefined;
    // "wl_seat" = 7 chars + NUL = 8 → already 4-aligned → 4(len) + 8 = 12
    try std.testing.expectEqual(@as(usize, 12), putString(&buffer, "wl_seat"));
    try std.testing.expectEqual(@as(u32, 8), getU32(buffer[0..]));
    // "abc" = 3 + NUL = 4 → 4(len) + 4 = 8
    try std.testing.expectEqual(@as(usize, 8), putString(&buffer, "abc"));
    // "ab" = 2 + NUL = 3 → padded to 4 → 4 + 4 = 8
    try std.testing.expectEqual(@as(usize, 8), putString(&buffer, "ab"));
}

test "u32 round-trip little-endian" {
    var buffer: [4]u8 = undefined;
    putU32(&buffer, 0x12345678);
    try std.testing.expectEqual(@as(u8, 0x78), buffer[0]);
    try std.testing.expectEqual(@as(u32, 0x12345678), getU32(&buffer));
}
