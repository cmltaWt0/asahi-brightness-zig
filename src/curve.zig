//! Lux → backlight-percent mapping via a piecewise-linear curve.
//!
//! Pure and decoupled: it takes the curve, floor, and optional cutoff
//! explicitly rather than a Channel struct, so it has no dependency on config
//! and is trivially testable.

const std = @import("std");

/// One control point on the curve. The curve must be sorted by `lux` ascending.
pub const Point = struct {
    lux: f32,
    pct: f32,
};

/// Map `lux` to a target percent. Returns 0 at/above `cutoff_lux` (keyboard
/// hard-off). Below the first point clamps to it; above the last clamps to it.
/// Never returns below `min_pct` (except the hard cutoff to 0).
pub fn targetPct(curve: []const Point, lux: f32, min_pct: f32, cutoff_lux: ?f32) f32 {
    if (cutoff_lux) |cut| {
        if (lux >= cut) return 0.0;
    }
    std.debug.assert(curve.len > 0);

    if (lux <= curve[0].lux) return @max(curve[0].pct, min_pct);
    const last = curve[curve.len - 1];
    if (lux >= last.lux) return last.pct;

    var index: usize = 0;
    while (index + 1 < curve.len) : (index += 1) {
        const low = curve[index];
        const high = curve[index + 1];
        if (lux >= low.lux and lux <= high.lux) {
            const frac: f32 = if (high.lux == low.lux)
                0.0
            else
                (lux - low.lux) / (high.lux - low.lux);
            const pct = low.pct + frac * (high.pct - low.pct);
            return @max(pct, min_pct);
        }
    }
    return min_pct;
}

test "interpolates midpoint" {
    const curve = [_]Point{ .{ .lux = 0, .pct = 0 }, .{ .lux = 100, .pct = 100 } };
    try std.testing.expectApproxEqAbs(@as(f32, 50.0), targetPct(&curve, 50.0, 0.0, null), 0.001);
}

test "clamps to min_pct below the curve" {
    const curve = [_]Point{ .{ .lux = 0, .pct = 0 }, .{ .lux = 100, .pct = 100 } };
    try std.testing.expectApproxEqAbs(@as(f32, 5.0), targetPct(&curve, 0.0, 5.0, null), 0.001);
}

test "applies the hard cutoff" {
    const curve = [_]Point{ .{ .lux = 0, .pct = 50 }, .{ .lux = 100, .pct = 50 } };
    try std.testing.expectEqual(@as(f32, 0.0), targetPct(&curve, 200.0, 0.0, 150.0));
    try std.testing.expectApproxEqAbs(@as(f32, 50.0), targetPct(&curve, 100.0, 0.0, 150.0), 0.001);
}

test "clamps to endpoints outside the range" {
    const curve = [_]Point{ .{ .lux = 10, .pct = 20 }, .{ .lux = 100, .pct = 80 } };
    try std.testing.expectApproxEqAbs(@as(f32, 20.0), targetPct(&curve, 5.0, 0.0, null), 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 80.0), targetPct(&curve, 5000.0, 0.0, null), 0.001);
}
