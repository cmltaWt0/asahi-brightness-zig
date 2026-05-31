const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Single executable module. Internal source files (curve.zig, …) are pulled
    // in with plain `@import` — no package/module plumbing needed within a crate.
    const exe = b.addExecutable(.{
        .name = "asahi-brightness-zig",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    b.installArtifact(exe);

    // `zig build run`
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);
    const run_step = b.step("run", "Run the daemon");
    run_step.dependOn(&run_cmd.step);

    // `zig build test` — runs every `test` block reachable from src/main.zig.
    const exe_tests = b.addTest(.{ .root_module = exe.root_module });
    const run_exe_tests = b.addRunArtifact(exe_tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_exe_tests.step);

    addDeployStep(b);
}

/// `zig build deploy` — configure the whole infrastructure on this machine:
/// install a ReleaseSafe binary to ~/.local/bin, the systemd user unit to
/// ~/.config/systemd/user, and the backlight udev rule to /etc/udev/rules.d
/// (the udev bits need root → sudo), then reload systemd/udev and restart the
/// service if it's already running. No shell script — the build graph owns it.
fn addDeployStep(b: *std.Build) void {
    const home = b.graph.environ_map.get("HOME") orelse
        @panic("$HOME is not set — cannot determine the user install paths");

    // ReleaseSafe build for deployment, regardless of -Doptimize. The daemon is
    // idle-bound, so keeping the safety checks is a good trade.
    const daemon = b.addExecutable(.{
        .name = "asahi-brightness-zig",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
            .strip = true, // a daemon needs no debug info; keeps the footprint small
        }),
    });

    // Binary → ~/.local/bin (install -D creates leading dirs).
    const install_bin = b.addSystemCommand(&.{ "install", "-D", "-m", "0755" });
    install_bin.addFileArg(daemon.getEmittedBin());
    install_bin.addArg(b.fmt("{s}/.local/bin/asahi-brightness-zig", .{home}));

    // systemd user unit → ~/.config/systemd/user, then daemon-reload.
    const install_unit = b.addSystemCommand(&.{ "install", "-D", "-m", "0644" });
    install_unit.addFileArg(b.path("packaging/asahi-brightness-zig.service"));
    install_unit.addArg(b.fmt("{s}/.config/systemd/user/asahi-brightness-zig.service", .{home}));

    const daemon_reload = b.addSystemCommand(&.{ "systemctl", "--user", "daemon-reload" });
    daemon_reload.step.dependOn(&install_unit.step);

    // Apply the new binary to a running service (no-op if not running).
    const restart = b.addSystemCommand(&.{ "systemctl", "--user", "try-restart", "asahi-brightness-zig.service" });
    restart.step.dependOn(&install_bin.step);
    restart.step.dependOn(&daemon_reload.step);

    // udev rule → /etc/udev/rules.d (root), reload, and re-trigger so the
    // backlight nodes become group-writable immediately.
    const install_udev = b.addSystemCommand(&.{ "sudo", "install", "-D", "-m", "0644" });
    install_udev.addFileArg(b.path("packaging/99-asahi-brightness.rules"));
    install_udev.addArg("/etc/udev/rules.d/99-asahi-brightness.rules");

    const udev_reload = b.addSystemCommand(&.{ "sudo", "udevadm", "control", "--reload-rules" });
    udev_reload.step.dependOn(&install_udev.step);
    const trigger_backlight = b.addSystemCommand(&.{ "sudo", "udevadm", "trigger", "--subsystem-match=backlight", "--action=add" });
    trigger_backlight.step.dependOn(&udev_reload.step);
    const trigger_leds = b.addSystemCommand(&.{ "sudo", "udevadm", "trigger", "--subsystem-match=leds", "--action=add" });
    trigger_leds.step.dependOn(&udev_reload.step);

    const deploy = b.step("deploy", "Install binary + systemd user unit + udev rule, reload, and restart if running");
    deploy.dependOn(&restart.step);
    deploy.dependOn(&trigger_backlight.step);
    deploy.dependOn(&trigger_leds.step);
}
