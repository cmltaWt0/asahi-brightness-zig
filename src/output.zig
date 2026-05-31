//! Backlight output: read/write a sysfs brightness file (display or keyboard).
//!
//! Zig 0.16: file I/O goes through `std.Io`. Reads use `Dir.readFile`, writes
//! use `Dir.writeFile` (raw `posix.write`/`close` no longer exist). The pure
//! raw<->percent conversions need no Io and stay unit-tested.

const std = @import("std");
const Io = std.Io;
const Dir = std.Io.Dir;

const path_capacity = 256;

pub const Backlight = struct {
    io: Io,
    max: u32,
    path_buffer: [path_capacity]u8,
    path_len: usize,
    last_written: ?u32 = null,

    pub fn open(io: Io, class: []const u8, device: []const u8) !Backlight {
        const root = if (std.mem.eql(u8, class, "backlight"))
            "/sys/class/backlight"
        else if (std.mem.eql(u8, class, "leds"))
            "/sys/class/leds"
        else
            return error.UnknownClass;

        var scratch: [path_capacity]u8 = undefined;
        const max_path = try std.fmt.bufPrint(&scratch, "{s}/{s}/max_brightness", .{ root, device });
        const max = try readU32(io, max_path);
        if (max == 0) return error.ZeroMaxBrightness;

        var backlight = Backlight{ .io = io, .max = max, .path_buffer = undefined, .path_len = 0 };
        const brightness_path = try std.fmt.bufPrint(&backlight.path_buffer, "{s}/{s}/brightness", .{ root, device });
        backlight.path_len = brightness_path.len;

        // Seed last_written from the current value so external-change detection
        // works from the first tick (the dark-room fix).
        backlight.last_written = backlight.readRaw() catch null;
        return backlight;
    }

    fn brightnessPath(self: *const Backlight) []const u8 {
        return self.path_buffer[0..self.path_len];
    }

    pub fn readRaw(self: *const Backlight) !u32 {
        return readU32(self.io, self.brightnessPath());
    }

    pub fn currentPct(self: *const Backlight) !f32 {
        return rawToPct(try self.readRaw(), self.max);
    }

    pub fn syncLastWritten(self: *Backlight) !void {
        self.last_written = try self.readRaw();
    }

    pub fn detectExternalChange(self: *const Backlight) !bool {
        const last = self.last_written orelse return false;
        const current = try self.readRaw();
        const diff = if (current > last) current - last else last - current;
        return diff > 1;
    }

    pub fn writeRaw(self: *Backlight, value: u32) !void {
        const clamped = @min(value, self.max);
        var buffer: [16]u8 = undefined;
        const text = try std.fmt.bufPrint(&buffer, "{d}", .{clamped});
        try Dir.cwd().writeFile(self.io, .{ .sub_path = self.brightnessPath(), .data = text });
        self.last_written = clamped;
    }
};

pub fn rawToPct(raw: u32, max: u32) f32 {
    return @as(f32, @floatFromInt(raw)) / @as(f32, @floatFromInt(max)) * 100.0;
}

pub fn pctToRaw(pct: f32, max: u32) u32 {
    const clamped = std.math.clamp(pct, 0.0, 100.0);
    return @intFromFloat(@round(clamped / 100.0 * @as(f32, @floatFromInt(max))));
}

fn readU32(io: Io, path: []const u8) !u32 {
    var buffer: [32]u8 = undefined;
    const bytes = try Dir.cwd().readFile(io, path, &buffer);
    return std.fmt.parseInt(u32, std.mem.trim(u8, bytes, " \t\r\n"), 10);
}

test "pctToRaw rounds and clamps" {
    try std.testing.expectEqual(@as(u32, 250), pctToRaw(50.0, 500));
    try std.testing.expectEqual(@as(u32, 500), pctToRaw(150.0, 500));
    try std.testing.expectEqual(@as(u32, 0), pctToRaw(-5.0, 500));
    try std.testing.expectEqual(@as(u32, 65), pctToRaw(13.0, 500));
}

test "rawToPct" {
    try std.testing.expectApproxEqAbs(@as(f32, 50.0), rawToPct(250, 500), 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 100.0), rawToPct(500, 500), 0.001);
}
