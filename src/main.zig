//! Entry point: parse the CLI, then either run the daemon (the epoll reactor)
//! or send a control command to a running one over the IPC socket.

const std = @import("std");
const cli = @import("cli.zig");
const config = @import("config.zig");
const ipc = @import("ipc.zig");
const reactor = @import("reactor.zig");

/// 0.16 hands `main` a process.Init carrying io / gpa / arena / args / environ.
pub fn main(init: std.process.Init) !void {
    var args = std.process.Args.Iterator.init(init.minimal.args);
    _ = args.skip(); // argv[0]

    const command = cli.parse(&args) catch |err| {
        std.debug.print(
            "argument error: {t}\n" ++
                "usage: asahi-brightness-zig [run|status|pause N|resume|nudge ±N|dump-config] [--config PATH]\n",
            .{err},
        );
        return;
    };

    const socket_path = try ipc.socketPath(init.arena.allocator(), init.environ_map.get("XDG_RUNTIME_DIR"));

    switch (command) {
        .run => |path| try reactor.run(init.io, resolveConfig(init, path), socket_path, try waylandSocketPath(init)),
        .dump_config => |path| try dumpConfig(init.io, resolveConfig(init, path)),
        .status => sendIpc(init.io, socket_path, "status"),
        .unpause => sendIpc(init.io, socket_path, "resume"),
        .pause => |seconds| {
            var line: [32]u8 = undefined;
            sendIpc(init.io, socket_path, std.fmt.bufPrint(&line, "pause {d}", .{seconds}) catch "pause");
        },
        .nudge => |delta| {
            var line: [32]u8 = undefined;
            sendIpc(init.io, socket_path, std.fmt.bufPrint(&line, "nudge {d}", .{delta}) catch "nudge");
        },
    }
}

/// Resolve the compositor socket from $WAYLAND_DISPLAY (absolute path or a name
/// under $XDG_RUNTIME_DIR). null → no compositor → run without idle integration.
fn waylandSocketPath(init: std.process.Init) !?[:0]const u8 {
    const display = init.environ_map.get("WAYLAND_DISPLAY") orelse return null;
    const allocator = init.arena.allocator();
    if (display.len > 0 and display[0] == '/') return try allocator.dupeZ(u8, display);
    const runtime = init.environ_map.get("XDG_RUNTIME_DIR") orelse return null;
    return try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ runtime, display }, 0);
}

/// `--config PATH` (explicit) loads that file as-is; otherwise resolve the XDG
/// path and write a default config on first run. Both fall back to built-in
/// defaults on error.
fn resolveConfig(init: std.process.Init, explicit: ?[]const u8) config.Config {
    const loaded = if (explicit) |path|
        config.load(init.io, init.arena.allocator(), path)
    else
        config.loadOrInit(init.io, init.arena.allocator(), init.environ_map);
    return loaded catch |err| {
        std.debug.print("config: {t} — falling back to defaults\n", .{err});
        return config.defaults();
    };
}

fn dumpConfig(io: std.Io, cfg: config.Config) !void {
    var buffer: [4096]u8 = undefined;
    var file_writer = std.Io.File.stdout().writer(io, &buffer);
    try std.zon.stringify.serialize(cfg, .{}, &file_writer.interface);
    try file_writer.interface.flush();
}

/// Send one request to the running daemon and print its reply to stdout.
fn sendIpc(io: std.Io, socket_path: [:0]const u8, request: []const u8) void {
    var reply_buffer: [512]u8 = undefined;
    const reply = ipc.query(socket_path, request, &reply_buffer) catch |err| {
        std.debug.print("ipc: {t} — is the daemon running?\n", .{err});
        return;
    };
    var out_buffer: [512]u8 = undefined;
    var file_writer = std.Io.File.stdout().writer(io, &out_buffer);
    file_writer.interface.writeAll(reply) catch {};
    file_writer.interface.flush() catch {};
}

// Pull each module's `test` blocks into the test binary.
test {
    _ = @import("curve.zig");
    _ = @import("ramp.zig");
    _ = @import("sensor.zig");
    _ = @import("output.zig");
    _ = @import("config.zig");
    _ = @import("cli.zig");
    _ = @import("ipc.zig");
    _ = @import("wayland.zig");
    _ = @import("reactor.zig");
}
