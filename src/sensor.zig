//! Ambient light sensor: discover the AOP ALS in IIO sysfs and read smoothed lux.
//!
//! Zig 0.16: file I/O moved behind `std.Io`. We carry an `Io` and use the
//! `std.Io.Dir` helpers (`readFile`, `openDirAbsolute`, `iterate`). The EMA math
//! stays a pure function so it's testable without an Io or sysfs.

const std = @import("std");
const Io = std.Io;
const Dir = std.Io.Dir;

const als_name = "aop-sensors-als";
const iio_root = "/sys/bus/iio/devices";
const path_capacity = 256;
/// How often to re-scan IIO while the ALS hasn't appeared yet.
const wait_poll_seconds = 5;

pub const LuxSample = struct {
    raw: f32,
    smoothed: f32,
};

pub const Sensor = struct {
    io: Io,
    path_buffer: [path_capacity]u8,
    path_len: usize,
    alpha: f32,
    smoothed: ?f32 = null,

    pub fn init(io: Io, alpha: f32) !Sensor {
        var sensor = Sensor{ .io = io, .path_buffer = undefined, .path_len = 0, .alpha = alpha };
        sensor.path_len = try discover(io, &sensor.path_buffer);
        return sensor;
    }

    /// Like `init`, but if the ALS isn't there (yet) — e.g. the calibration
    /// firmware `apple/aop-als-cal.bin` is missing so `iio_aop_als` never
    /// probes — keep re-scanning every `wait_poll_seconds` instead of failing,
    /// so the systemd unit doesn't crash-loop. Any other error still fails.
    pub fn waitFor(io: Io, alpha: f32) !Sensor {
        var announced = false;
        while (true) {
            if (init(io, alpha)) |sensor| {
                if (announced) std.debug.print("ambient light sensor '{s}' appeared\n", .{als_name});
                return sensor;
            } else |err| switch (err) {
                error.AlsNotFound => {},
                else => return err,
            }
            if (!announced) {
                std.debug.print(
                    "ambient light sensor '{s}' not found; waiting (re-checking every {d} s)\n",
                    .{ als_name, wait_poll_seconds },
                );
                announced = true;
            }
            try io.sleep(.fromSeconds(wait_poll_seconds), .awake);
        }
    }

    fn luxPath(self: *const Sensor) []const u8 {
        return self.path_buffer[0..self.path_len];
    }

    pub fn sample(self: *Sensor) !LuxSample {
        const raw = try readLux(self.io, self.luxPath());
        const smoothed = emaStep(self.smoothed, raw, self.alpha);
        self.smoothed = smoothed;
        return .{ .raw = raw, .smoothed = smoothed };
    }

    pub fn lastSmoothed(self: *const Sensor) f32 {
        return self.smoothed orelse 0.0;
    }
};

fn emaStep(previous: ?f32, raw: f32, alpha: f32) f32 {
    return if (previous) |prev| alpha * raw + (1.0 - alpha) * prev else raw;
}

fn discover(io: Io, out: []u8) !usize {
    var dir = try Dir.openDirAbsolute(io, iio_root, .{ .iterate = true });
    defer dir.close(io);

    var name_buffer: [64]u8 = undefined;
    var scratch: [path_capacity]u8 = undefined;

    var iter = dir.iterate();
    while (try iter.next(io)) |entry| {
        const name_path = std.fmt.bufPrint(&scratch, "{s}/{s}/name", .{ iio_root, entry.name }) catch continue;
        const name = Dir.cwd().readFile(io, name_path, &name_buffer) catch continue;
        if (!std.mem.eql(u8, std.mem.trim(u8, name, " \t\r\n"), als_name)) continue;

        const lux_path = try std.fmt.bufPrint(out, "{s}/{s}/in_illuminance_input", .{ iio_root, entry.name });
        Dir.cwd().access(io, lux_path, .{}) catch continue;
        return lux_path.len;
    }
    return error.AlsNotFound;
}

fn readLux(io: Io, path: []const u8) !f32 {
    var buffer: [64]u8 = undefined;
    const bytes = try Dir.cwd().readFile(io, path, &buffer);
    return std.fmt.parseFloat(f32, std.mem.trim(u8, bytes, " \t\r\n"));
}

test "ema seeds with the first sample, then blends" {
    try std.testing.expectApproxEqAbs(@as(f32, 10.0), emaStep(null, 10.0, 0.2), 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 12.0), emaStep(10.0, 20.0, 0.2), 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 20.0), emaStep(10.0, 20.0, 1.0), 0.001);
}
