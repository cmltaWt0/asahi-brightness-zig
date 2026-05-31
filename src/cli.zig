//! Command-line parsing (hand-rolled).
//! CLI: run (default), status, pause [N], resume, nudge <delta>, dump-config,
//! with a global --config <path>.

const std = @import("std");

pub const Command = union(enum) {
    run: ?[]const u8, // optional --config path
    dump_config: ?[]const u8,
    status,
    pause: u64, // seconds; 0 = until resume
    unpause, // "resume" — keyword, so the field is named unpause
    nudge: i32,
};

pub const ParseError = error{ UnknownCommand, MissingArgument, BadNumber, MissingConfigPath };

/// Parse already-skipped-past-argv0 args. `--config PATH` may appear anywhere.
pub fn parse(iter: *std.process.Args.Iterator) ParseError!Command {
    var config_path: ?[]const u8 = null;
    var subcommand: ?[]const u8 = null;
    var operand: ?[]const u8 = null;

    while (iter.next()) |arg| {
        if (std.mem.eql(u8, arg, "--config")) {
            config_path = iter.next() orelse return error.MissingConfigPath;
        } else if (subcommand == null) {
            subcommand = arg;
        } else if (operand == null) {
            operand = arg;
        }
    }

    const name = subcommand orelse "run";
    if (std.mem.eql(u8, name, "run")) return .{ .run = config_path };
    if (std.mem.eql(u8, name, "dump-config")) return .{ .dump_config = config_path };
    if (std.mem.eql(u8, name, "status")) return .status;
    if (std.mem.eql(u8, name, "resume")) return .unpause;
    if (std.mem.eql(u8, name, "pause")) {
        const seconds = if (operand) |value|
            (std.fmt.parseInt(u64, value, 10) catch return error.BadNumber)
        else
            0;
        return .{ .pause = seconds };
    }
    if (std.mem.eql(u8, name, "nudge")) {
        const value = operand orelse return error.MissingArgument;
        return .{ .nudge = std.fmt.parseInt(i32, value, 10) catch return error.BadNumber };
    }
    return error.UnknownCommand;
}

fn iteratorFor(argv: []const [*:0]const u8) std.process.Args.Iterator {
    var iter = std.process.Args.Iterator.init(.{ .vector = argv });
    _ = iter.skip(); // argv[0]
    return iter;
}

test "default command is run" {
    var iter = iteratorFor(&.{"prog"});
    try std.testing.expectEqual(@as(?[]const u8, null), (try parse(&iter)).run);
}

test "pause with seconds" {
    var iter = iteratorFor(&.{ "prog", "pause", "30" });
    try std.testing.expectEqual(@as(u64, 30), (try parse(&iter)).pause);
}

test "nudge with signed delta and --config" {
    var iter = iteratorFor(&.{ "prog", "--config", "/tmp/c.zon", "nudge", "-10" });
    try std.testing.expectEqual(@as(i32, -10), (try parse(&iter)).nudge);
}

test "unknown command errors" {
    var iter = iteratorFor(&.{ "prog", "frobnicate" });
    try std.testing.expectError(error.UnknownCommand, parse(&iter));
}
