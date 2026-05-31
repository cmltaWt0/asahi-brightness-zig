//! Daemon configuration: the Config/Channel types, built-in defaults, and ZON
//! loading.
//!
//! `defaults()` returns hardcoded values with curves pointing at static arrays
//! (no allocator); a ZON-loaded config fills the same struct, with the curve as
//! an allocated slice.

const std = @import("std");
const curve = @import("curve.zig");
const Io = std.Io;
const Dir = std.Io.Dir;
const process = std.process;

const app_subdir = "asahi-brightness-zig";
const config_filename = "config.zon";

pub const Channel = struct {
    enabled: bool,
    /// sysfs leaf, e.g. "apple-panel-bl" under /sys/class/<class>/.
    device: []const u8,
    /// "backlight" or "leds".
    class: []const u8,
    min_pct: f32,
    hysteresis_pct: f32,
    /// Above this lux the channel is forced to 0 (keyboard). null = no cutoff.
    cutoff_lux: ?f32,
    /// Piecewise-linear curve, sorted by lux ascending.
    curve: []const curve.Point,
};

pub const Config = struct {
    poll_interval_ms: u64,
    ramp_duration_ms: u64,
    ramp_steps: u32,
    ema_alpha: f32,
    override_timeout_s: u64,
    override_lux_drift_pct: f32,
    idle_timeout_ms: u32,
    idle_resume_grace_ms: u64,
    display: Channel,
    keyboard: Channel,
};

const display_curve = [_]curve.Point{
    .{ .lux = 0, .pct = 5 },
    .{ .lux = 10, .pct = 15 },
    .{ .lux = 50, .pct = 30 },
    .{ .lux = 200, .pct = 55 },
    .{ .lux = 600, .pct = 80 },
    .{ .lux = 2000, .pct = 100 },
};

const keyboard_curve = [_]curve.Point{
    .{ .lux = 0, .pct = 40 },
    .{ .lux = 20, .pct = 25 },
    .{ .lux = 80, .pct = 10 },
    .{ .lux = 150, .pct = 0 },
};

pub fn defaults() Config {
    return .{
        .poll_interval_ms = 250,
        .ramp_duration_ms = 200,
        .ramp_steps = 20,
        .ema_alpha = 0.2,
        .override_timeout_s = 60,
        .override_lux_drift_pct = 75,
        .idle_timeout_ms = 30_000,
        .idle_resume_grace_ms = 500,
        .display = .{
            .enabled = true,
            .device = "apple-panel-bl",
            .class = "backlight",
            .min_pct = 5,
            .hysteresis_pct = 1.5,
            .cutoff_lux = null,
            .curve = &display_curve,
        },
        .keyboard = .{
            .enabled = true,
            .device = "kbd_backlight",
            .class = "leds",
            .min_pct = 0,
            .hysteresis_pct = 2,
            .cutoff_lux = 150,
            .curve = &keyboard_curve,
        },
    };
}

/// Parse a ZON config from `source` into a Config. Allocations (curve slices,
/// device strings) come from `gpa` — pass an arena that outlives the Config.
/// `free_on_error = false` because arena cleanup makes per-value freeing moot.
pub fn parse(gpa: std.mem.Allocator, source: [:0]const u8) !Config {
    // `fromSliceAlloc` (not `fromSlice`) because Config owns slices/strings.
    return std.zon.parse.fromSliceAlloc(Config, gpa, source, null, .{ .free_on_error = false });
}

/// Load config from an explicit `path`, or return built-in defaults if it's
/// absent. For the default XDG path with first-run write, see `loadOrInit`.
pub fn load(io: Io, gpa: std.mem.Allocator, path: []const u8) !Config {
    var buffer: [8 * 1024]u8 = undefined;
    const bytes = Dir.cwd().readFile(io, path, &buffer) catch |err| switch (err) {
        error.FileNotFound => return defaults(),
        else => return err,
    };
    if (bytes.len >= buffer.len) return error.ConfigTooLarge;
    buffer[bytes.len] = 0; // ZON parsing wants a sentinel-terminated source
    return parse(gpa, buffer[0..bytes.len :0]);
}

const Paths = struct { dir: []const u8, file: []const u8 };

/// Resolve `$XDG_CONFIG_HOME/asahi-brightness-zig/config.zon`, falling back to
/// `$HOME/.config/asahi-brightness-zig/config.zon`.
fn defaultPaths(gpa: std.mem.Allocator, environ: *const process.Environ.Map) !Paths {
    if (environ.get("XDG_CONFIG_HOME")) |xdg| {
        const dir = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ xdg, app_subdir });
        return .{ .dir = dir, .file = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ dir, config_filename }) };
    }
    const home = environ.get("HOME") orelse return error.NoConfigHome;
    const dir = try std.fmt.allocPrint(gpa, "{s}/.config/{s}", .{ home, app_subdir });
    return .{ .dir = dir, .file = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ dir, config_filename }) };
}

/// Load from the default XDG path; on first run (file absent) write the default
/// config there so the user has something to edit, then return defaults.
pub fn loadOrInit(io: Io, gpa: std.mem.Allocator, environ: *const process.Environ.Map) !Config {
    const paths = defaultPaths(gpa, environ) catch {
        std.debug.print("config: no XDG_CONFIG_HOME or HOME — using built-in defaults\n", .{});
        return defaults();
    };

    var buffer: [8 * 1024]u8 = undefined;
    const bytes = Dir.cwd().readFile(io, paths.file, &buffer) catch |err| switch (err) {
        error.FileNotFound => {
            writeDefault(io, paths.dir, paths.file) catch |write_err| {
                std.debug.print("config: couldn't write {s} ({t}); using defaults\n", .{ paths.file, write_err });
                return defaults();
            };
            std.debug.print("config: wrote default config to {s}\n", .{paths.file});
            return defaults();
        },
        else => return err,
    };
    if (bytes.len >= buffer.len) return error.ConfigTooLarge;
    buffer[bytes.len] = 0;
    return parse(gpa, buffer[0..bytes.len :0]);
}

fn writeDefault(io: Io, dir: []const u8, file: []const u8) !void {
    try Dir.cwd().createDirPath(io, dir); // create ~/.config/asahi-brightness-zig
    var handle = try Dir.cwd().createFile(io, file, .{});
    defer handle.close(io);
    var buffer: [4096]u8 = undefined;
    var writer = handle.writer(io, &buffer);
    try std.zon.stringify.serialize(defaults(), .{}, &writer.interface);
    try writer.interface.flush();
}

test "parses a ZON config into the typed struct" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const source =
        \\.{
        \\    .poll_interval_ms = 100,
        \\    .ramp_duration_ms = 200,
        \\    .ramp_steps = 20,
        \\    .ema_alpha = 0.3,
        \\    .override_timeout_s = 60,
        \\    .override_lux_drift_pct = 75,
        \\    .idle_timeout_ms = 30000,
        \\    .idle_resume_grace_ms = 500,
        \\    .display = .{
        \\        .enabled = true,
        \\        .device = "apple-panel-bl",
        \\        .class = "backlight",
        \\        .min_pct = 10,
        \\        .hysteresis_pct = 1.5,
        \\        .cutoff_lux = null,
        \\        .curve = .{ .{ .lux = 0, .pct = 8 }, .{ .lux = 100, .pct = 100 } },
        \\    },
        \\    .keyboard = .{
        \\        .enabled = false,
        \\        .device = "kbd_backlight",
        \\        .class = "leds",
        \\        .min_pct = 0,
        \\        .hysteresis_pct = 2,
        \\        .cutoff_lux = 150,
        \\        .curve = .{ .{ .lux = 0, .pct = 40 } },
        \\    },
        \\}
    ;
    const cfg = try parse(arena.allocator(), source);
    try std.testing.expectEqual(@as(u64, 100), cfg.poll_interval_ms);
    try std.testing.expectApproxEqAbs(@as(f32, 10.0), cfg.display.min_pct, 0.001);
    try std.testing.expectEqual(@as(usize, 2), cfg.display.curve.len);
    try std.testing.expectApproxEqAbs(@as(f32, 8.0), cfg.display.curve[0].pct, 0.001);
    try std.testing.expect(!cfg.keyboard.enabled);
    try std.testing.expectEqual(@as(?f32, 150.0), cfg.keyboard.cutoff_lux);
    try std.testing.expectEqualStrings("apple-panel-bl", cfg.display.device);
}

test "defaults are well-formed" {
    const config = defaults();
    try std.testing.expect(config.display.curve.len > 0);
    try std.testing.expect(config.ramp_steps > 0);
    try std.testing.expect(config.ema_alpha > 0.0 and config.ema_alpha <= 1.0);
}
