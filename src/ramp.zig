//! Smooth ramp: a sequence of intermediate raw values from `from` to `to`.
//!
//! An allocation-free iterator — the reactor holds a `Ramp` and pulls one value
//! per ramp-timer tick via `next()`; when it returns null the ramp is done. The
//! final value emitted is always exactly `to`.

const std = @import("std");

pub const Ramp = struct {
    from: u32,
    to: u32,
    steps: u32,
    emitted: u32 = 0,

    pub fn init(from: u32, to: u32, steps: u32) Ramp {
        return .{ .from = from, .to = to, .steps = steps };
    }

    /// Next raw value, or null once the ramp is exhausted. A degenerate ramp
    /// (no steps, or from == to) emits a single jump straight to `to`.
    pub fn next(self: *Ramp) ?u32 {
        if (self.steps == 0 or self.from == self.to) {
            if (self.emitted != 0) return null;
            self.emitted = 1;
            return self.to;
        }
        if (self.emitted >= self.steps) return null;
        self.emitted += 1;

        const from_f: f64 = @floatFromInt(self.from);
        const span: f64 = @as(f64, @floatFromInt(self.to)) - from_f;
        const frac: f64 = @as(f64, @floatFromInt(self.emitted)) / @as(f64, @floatFromInt(self.steps));
        // @intFromFloat truncates toward zero, so round first into an
        // integer-valued f64.
        return @intFromFloat(@round(from_f + span * frac));
    }

    pub fn done(self: Ramp) bool {
        if (self.steps == 0 or self.from == self.to) return self.emitted != 0;
        return self.emitted >= self.steps;
    }
};

/// Test helper: drain a ramp into `buffer`, returning the slice of values.
fn collect(ramp: *Ramp, buffer: []u32) []u32 {
    var count: usize = 0;
    while (ramp.next()) |value| {
        buffer[count] = value;
        count += 1;
    }
    return buffer[0..count];
}

test "ramps up monotonically, ending exactly at target" {
    var ramp = Ramp.init(0, 100, 10);
    var buffer: [16]u32 = undefined;
    const values = collect(&ramp, &buffer);

    try std.testing.expectEqual(@as(usize, 10), values.len);
    try std.testing.expectEqual(@as(u32, 100), values[values.len - 1]);
    var index: usize = 1;
    while (index < values.len) : (index += 1) {
        try std.testing.expect(values[index] >= values[index - 1]);
    }
}

test "ramps down monotonically, ending exactly at target" {
    var ramp = Ramp.init(100, 0, 10);
    var buffer: [16]u32 = undefined;
    const values = collect(&ramp, &buffer);

    try std.testing.expectEqual(@as(u32, 0), values[values.len - 1]);
    var index: usize = 1;
    while (index < values.len) : (index += 1) {
        try std.testing.expect(values[index] <= values[index - 1]);
    }
}

test "no-op ramp emits the target once" {
    var ramp = Ramp.init(50, 50, 10);
    var buffer: [16]u32 = undefined;
    const values = collect(&ramp, &buffer);

    try std.testing.expectEqual(@as(usize, 1), values.len);
    try std.testing.expectEqual(@as(u32, 50), values[0]);
}
