//! Single-threaded epoll reactor — the daemon's control loop.
//!
//! Drives display + keyboard channels from the ALS, with an IPC socket and
//! Wayland idle hand-off. Every wait condition is an fd on one epoll_wait:
//!   timerfd  sensor heartbeat (poll_interval_ms)
//!   timerfd  ramp stepper (shared; armed on a target change, disarmed when all drain)
//!   timerfd  one-shot pause expiry
//!   timerfd  one-shot resume-grace expiry
//!   signalfd SIGINT/SIGTERM → clean shutdown
//!   socket   IPC listener (accept + handle inline)
//!   socket   Wayland connection (ext-idle-notify-v1)

const std = @import("std");
const linux = std.os.linux;
const posix = std.posix;

const config_mod = @import("config.zig");
const curve = @import("curve.zig");
const ipc = @import("ipc.zig");
const output = @import("output.zig");
const ramp_mod = @import("ramp.zig");
const sensor_mod = @import("sensor.zig");
const wayland_mod = @import("wayland.zig");

const token_timer: u64 = 1;
const token_signal: u64 = 2;
const token_ramp: u64 = 3;
const token_ipc: u64 = 4;
const token_pause: u64 = 5;
const token_wayland: u64 = 6;
const token_grace: u64 = 7;

/// One controllable channel: its config, the (optional) backlight handle, the
/// last target we committed to, and any in-flight ramp. `backlight` is null when
/// the channel is disabled or its sysfs node couldn't be opened.
const ChannelState = struct {
    cfg: config_mod.Channel,
    backlight: ?output.Backlight,
    last_target: ?f32 = null,
    ramp: ?ramp_mod.Ramp = null,
    override_ticks: ?u32 = null, // remaining ticks of a manual override (null = none)
    override_anchor: f32 = 0, // smoothed lux when the override began

    fn open(io: std.Io, cfg: config_mod.Channel) ChannelState {
        const backlight: ?output.Backlight = if (!cfg.enabled)
            null
        else
            output.Backlight.open(io, cfg.class, cfg.device) catch |err| reason: {
                std.debug.print("channel {s} unavailable: {t}\n", .{ cfg.device, err });
                break :reason null;
            };
        return .{ .cfg = cfg, .backlight = backlight };
    }

    /// Compute this channel's target for `lux` (display also adds `nudge`); if it
    /// moved past hysteresis, queue a ramp. Returns true if a ramp was started.
    fn applyTarget(self: *ChannelState, lux: f32, ramp_steps: u32, nudge: i32) bool {
        if (self.backlight == null) return false;
        const backlight = &self.backlight.?;

        const base = curve.targetPct(self.cfg.curve, lux, self.cfg.min_pct, self.cfg.cutoff_lux);
        const target = if (base == 0.0)
            0.0
        else
            std.math.clamp(base + @as(f32, @floatFromInt(nudge)), self.cfg.min_pct, 100.0);

        const changed = if (self.last_target) |prev|
            @abs(prev - target) >= self.cfg.hysteresis_pct
        else
            true;
        if (!changed) return false;
        self.last_target = target;

        const from = backlight.readRaw() catch return false;
        const to = output.pctToRaw(target, backlight.max);
        if (from == to) return false;

        self.ramp = ramp_mod.Ramp.init(from, to, ramp_steps);
        std.debug.print(
            "{s}: lux={d:.1} target={d:.1}%  ramp {d} -> {d}\n",
            .{ self.cfg.device, lux, target, from, to },
        );
        return true;
    }

    /// Per-tick channel logic: expire/hold an active manual override, detect a
    /// fresh external change, else auto-control. Returns true if a ramp started.
    fn update(self: *ChannelState, lux: f32, nudge: i32, ramp_steps: u32, drift_pct: f32, timeout_ticks: u32) bool {
        if (self.backlight == null) return false;

        // Expire an active override: ticks exhausted OR lux drifted past the band.
        if (self.override_ticks) |remaining| {
            const drifted = if (self.override_anchor > 0.0)
                (@abs(lux - self.override_anchor) / self.override_anchor) * 100.0 >= drift_pct
            else
                false; // dark room: no meaningful anchor → rely on the timeout
            if (remaining == 0 or drifted) {
                self.override_ticks = null;
                self.syncBaseline(); // adopt the user's value so we don't re-detect it
                self.last_target = null; // force the curve to re-assert below
                std.debug.print("{s}: override expired ({s})\n", .{
                    self.cfg.device,
                    if (drifted) "lux drift" else "timeout",
                });
            } else {
                self.override_ticks = remaining - 1;
                return false; // still yielding this channel to the user
            }
        }

        // Detect a fresh external write (waybar slider / brightnessctl / fn-keys).
        if (self.detectExternal()) {
            self.override_ticks = timeout_ticks;
            self.override_anchor = lux;
            std.debug.print("{s}: external change detected → override\n", .{self.cfg.device});
            return false;
        }

        return self.applyTarget(lux, ramp_steps, nudge);
    }

    fn detectExternal(self: *const ChannelState) bool {
        if (self.backlight == null) return false;
        return self.backlight.?.detectExternalChange() catch false;
    }

    fn syncBaseline(self: *ChannelState) void {
        if (self.backlight == null) return;
        self.backlight.?.syncLastWritten() catch {};
    }

    fn rampStep(self: *ChannelState) void {
        if (self.ramp == null) return;
        const active = &self.ramp.?;
        const value = active.next();
        const finished = active.done();
        if (value) |raw| {
            if (self.backlight != null) {
                self.backlight.?.writeRaw(raw) catch |err|
                    std.debug.print("ramp write {s}: {t}\n", .{ self.cfg.device, err });
            }
        }
        if (finished) self.ramp = null;
    }

    fn ramping(self: *const ChannelState) bool {
        return self.ramp != null;
    }

    fn currentPctOrZero(self: *const ChannelState) f32 {
        if (self.backlight == null) return 0;
        return self.backlight.?.currentPct() catch 0;
    }
};

const Reactor = struct {
    config: config_mod.Config,
    sensor: sensor_mod.Sensor,
    channels: [2]ChannelState,
    last_lux: f32 = 0,
    nudge_pct: i32 = 0,
    paused: bool = false,
    idle: bool = false,
    in_grace: bool = false,
    wayland: ?wayland_mod.Idle = null,

    epoll_fd: posix.fd_t,
    timer_fd: posix.fd_t,
    ramp_fd: posix.fd_t,
    pause_fd: posix.fd_t,
    grace_fd: posix.fd_t,
    signal_fd: posix.fd_t,
    ipc_fd: posix.fd_t,

    /// One sensor tick: sample; unless paused / idle / in the resume grace
    /// window, re-target every channel (nudge biases display only) and arm the
    /// shared ramp timer if any moved.
    fn applyTick(self: *Reactor) void {
        const sample = self.sensor.sample() catch |err| {
            std.debug.print("sensor sample failed: {t}\n", .{err});
            return;
        };
        self.last_lux = sample.smoothed;
        if (self.paused or self.idle or self.in_grace) return;

        const interval = if (self.config.poll_interval_ms == 0) 250 else self.config.poll_interval_ms;
        const timeout_ticks: u32 = @intCast(self.config.override_timeout_s * 1000 / interval);
        const drift_pct = self.config.override_lux_drift_pct;

        var any_ramp = false;
        for (&self.channels, 0..) |*channel, index| {
            const nudge: i32 = if (index == 0) self.nudge_pct else 0;
            if (channel.update(sample.smoothed, nudge, self.config.ramp_steps, drift_pct, timeout_ticks)) any_ramp = true;
        }
        if (any_ramp) self.armRamp();
    }

    /// One ramp tick: step every channel; disarm once all ramps have drained.
    fn rampTick(self: *Reactor) void {
        for (&self.channels) |*channel| channel.rampStep();
        for (&self.channels) |*channel| {
            if (channel.ramping()) return; // at least one still ramping → keep firing
        }
        disarmTimer(self.ramp_fd);
    }

    fn armRamp(self: *Reactor) void {
        const step_ns = (self.config.ramp_duration_ms * std.time.ns_per_ms) / self.config.ramp_steps;
        const spec = intervalSpec(step_ns);
        _ = linux.timerfd_settime(self.ramp_fd, .{}, &spec, null);
    }

    /// Forget targets so the next tick re-asserts the curve, and stop pausing.
    fn resumeControl(self: *Reactor) void {
        self.paused = false;
        disarmTimer(self.pause_fd);
        for (&self.channels) |*channel| {
            channel.last_target = null;
            channel.override_ticks = null; // `resume` also clears manual overrides
        }
    }

    fn forgetTargets(self: *Reactor) void {
        for (&self.channels) |*channel| channel.last_target = null;
    }

    /// Compositor idle/resume hand-off: while idle we stop writing so the idle
    /// daemon owns the screen; on resume we wait a grace window before resuming.
    fn onIdleChange(self: *Reactor, now_idle: bool) void {
        if (now_idle) {
            self.idle = true;
            std.debug.print("idle: pausing writes\n", .{});
        } else {
            self.idle = false;
            self.in_grace = true;
            const spec = oneShotSpec(self.config.idle_resume_grace_ms * std.time.ns_per_ms);
            _ = linux.timerfd_settime(self.grace_fd, .{}, &spec, null);
            std.debug.print("idle: resumed ({d} ms grace)\n", .{self.config.idle_resume_grace_ms});
        }
    }

    /// Accept every pending IPC connection (nonblocking listener) and serve it.
    fn handleIpc(self: *Reactor) void {
        while (true) {
            const rc = linux.accept4(self.ipc_fd, null, null, linux.SOCK.CLOEXEC);
            if (@as(isize, @bitCast(rc)) < 0) break; // EAGAIN (drained) or error
            const conn: posix.fd_t = @intCast(rc);
            defer ipc.close(conn);

            var request_buffer: [128]u8 = undefined;
            const count = posix.read(conn, &request_buffer) catch continue;
            const request = std.mem.trim(u8, request_buffer[0..count], " \t\r\n");

            var reply_buffer: [256]u8 = undefined;
            ipc.writeAll(conn, self.handleRequest(request, &reply_buffer)) catch {};
        }
    }

    /// Parse one request, mutate state, return the reply bytes (into `buffer`).
    fn handleRequest(self: *Reactor, request: []const u8, buffer: []u8) []const u8 {
        if (std.mem.eql(u8, request, "status")) {
            return std.fmt.bufPrint(
                buffer,
                "lux {d:.1}\ndisplay {d:.1}\nkeyboard {d:.1}\npaused {}\nidle {}\nnudge {d}\noverride_display {}\noverride_keyboard {}\n",
                .{
                    self.last_lux,
                    self.channels[0].currentPctOrZero(),
                    self.channels[1].currentPctOrZero(),
                    self.paused,
                    self.idle,
                    self.nudge_pct,
                    self.channels[0].override_ticks != null,
                    self.channels[1].override_ticks != null,
                },
            ) catch "error: status format\n";
        }
        if (std.mem.eql(u8, request, "resume")) {
            self.resumeControl();
            return "ok\n";
        }
        if (std.mem.startsWith(u8, request, "pause")) {
            const arg = std.mem.trim(u8, request[5..], " \t");
            const seconds: u64 = if (arg.len == 0)
                0
            else
                (std.fmt.parseInt(u64, arg, 10) catch return "error: bad seconds\n");
            self.paused = true;
            if (seconds == 0) {
                disarmTimer(self.pause_fd); // indefinite, until `resume`
            } else {
                const spec = oneShotSpec(seconds * std.time.ns_per_s);
                _ = linux.timerfd_settime(self.pause_fd, .{}, &spec, null);
            }
            return "ok\n";
        }
        if (std.mem.startsWith(u8, request, "nudge")) {
            const arg = std.mem.trim(u8, request[5..], " \t");
            const delta = std.fmt.parseInt(i32, arg, 10) catch return "error: bad delta\n";
            self.nudge_pct = std.math.clamp(self.nudge_pct + delta, -50, 50);
            self.channels[0].last_target = null; // force display re-target next tick
            return "ok\n";
        }
        return "error: unknown request\n";
    }
};

pub fn run(
    io: std.Io,
    config: config_mod.Config,
    socket_path: [:0]const u8,
    wayland_socket_path: ?[:0]const u8,
) !void {
    var reactor = Reactor{
        .config = config,
        .sensor = try sensor_mod.Sensor.waitFor(io, config.ema_alpha),
        .channels = .{
            ChannelState.open(io, config.display),
            ChannelState.open(io, config.keyboard),
        },
        .epoll_fd = try sysFd(linux.epoll_create1(linux.EPOLL.CLOEXEC)),
        .timer_fd = try sysFd(linux.timerfd_create(.MONOTONIC, .{ .CLOEXEC = true })),
        .ramp_fd = try sysFd(linux.timerfd_create(.MONOTONIC, .{ .CLOEXEC = true })),
        .pause_fd = try sysFd(linux.timerfd_create(.MONOTONIC, .{ .CLOEXEC = true })),
        .grace_fd = try sysFd(linux.timerfd_create(.MONOTONIC, .{ .CLOEXEC = true })),
        .ipc_fd = try ipc.bindListener(socket_path),
        .signal_fd = undefined,
    };

    // signalfd: block default delivery first, then receive signals as fd reads.
    var mask = posix.sigemptyset();
    posix.sigaddset(&mask, posix.SIG.INT);
    posix.sigaddset(&mask, posix.SIG.TERM);
    posix.sigprocmask(posix.SIG.BLOCK, &mask, null);
    reactor.signal_fd = try posix.signalfd(-1, &mask, linux.SFD.CLOEXEC);

    // Wayland idle is optional: no compositor / no ext-idle-notify → run without it.
    if (wayland_socket_path) |path| {
        reactor.wayland = wayland_mod.Idle.connect(path, config.idle_timeout_ms) catch |err| reason: {
            std.debug.print("wayland: idle integration disabled ({t})\n", .{err});
            break :reason null;
        };
    }

    try addFd(reactor.epoll_fd, reactor.timer_fd, token_timer);
    try addFd(reactor.epoll_fd, reactor.signal_fd, token_signal);
    try addFd(reactor.epoll_fd, reactor.ramp_fd, token_ramp);
    try addFd(reactor.epoll_fd, reactor.pause_fd, token_pause);
    try addFd(reactor.epoll_fd, reactor.grace_fd, token_grace);
    try addFd(reactor.epoll_fd, reactor.ipc_fd, token_ipc);
    if (reactor.wayland) |*wl| try addFd(reactor.epoll_fd, wl.fd, token_wayland);

    // Arm the sensor heartbeat.
    const poll_spec = intervalSpec(config.poll_interval_ms * std.time.ns_per_ms);
    try expectOk(linux.timerfd_settime(reactor.timer_fd, .{}, &poll_spec, null));

    std.debug.print("asahi-brightness-zig: reactor up (ipc {s}, idle {s})\n", .{
        socket_path,
        if (reactor.wayland != null) "on" else "off",
    });
    for (reactor.channels) |channel| {
        if (channel.backlight) |handle| {
            std.debug.print("  channel {s}: ready (max {d})\n", .{ channel.cfg.device, handle.max });
        } else {
            std.debug.print("  channel {s}: disabled/unavailable\n", .{channel.cfg.device});
        }
    }

    reactor.applyTick(); // prime immediately

    var events: [16]linux.epoll_event = undefined;
    loop: while (true) {
        const rc = linux.epoll_wait(reactor.epoll_fd, &events, events.len, -1);
        const ready = if (@as(isize, @bitCast(rc)) < 0) 0 else rc; // EINTR/error → spin
        for (events[0..ready]) |event| {
            switch (event.data.u64) {
                token_timer => {
                    drainFd(reactor.timer_fd);
                    reactor.applyTick();
                },
                token_ramp => {
                    drainFd(reactor.ramp_fd);
                    reactor.rampTick();
                },
                token_pause => {
                    drainFd(reactor.pause_fd);
                    reactor.resumeControl();
                },
                token_grace => {
                    drainFd(reactor.grace_fd);
                    reactor.in_grace = false;
                    reactor.forgetTargets();
                    std.debug.print("idle: grace elapsed — auto control resumed\n", .{});
                },
                token_wayland => {
                    // Read events; if idle flipped, apply it outside the wayland borrow.
                    var flip: ?bool = null;
                    if (reactor.wayland) |*wl| {
                        wl.dispatch();
                        if (wl.takeChange()) flip = wl.is_idle;
                    }
                    if (flip) |now_idle| reactor.onIdleChange(now_idle);
                },
                token_ipc => reactor.handleIpc(),
                token_signal => {
                    drainFd(reactor.signal_fd);
                    std.debug.print("\nshutdown\n", .{});
                    break :loop;
                },
                else => {},
            }
        }
    }

    _ = linux.unlink(socket_path.ptr); // tidy the socket file on the way out
}

/// Raw linux syscalls return a usize that is `-errno` on failure. Map that to a
/// Zig error (a daemon doesn't need the specific errno) and to an fd on success.
fn expectOk(rc: usize) !void {
    if (@as(isize, @bitCast(rc)) < 0) return error.SyscallFailed;
}

fn sysFd(rc: usize) !posix.fd_t {
    try expectOk(rc);
    return @intCast(rc);
}

fn addFd(epoll_fd: posix.fd_t, fd: posix.fd_t, token: u64) !void {
    var event = linux.epoll_event{ .events = linux.EPOLL.IN, .data = .{ .u64 = token } };
    try expectOk(linux.epoll_ctl(epoll_fd, linux.EPOLL.CTL_ADD, fd, &event));
}

/// Repeating itimerspec: initial fire and interval both `ns`.
fn intervalSpec(ns: u64) linux.itimerspec {
    const ts = linux.timespec{
        .sec = @intCast(ns / std.time.ns_per_s),
        .nsec = @intCast(ns % std.time.ns_per_s),
    };
    return .{ .it_interval = ts, .it_value = ts };
}

/// One-shot itimerspec: fires once after `ns`, then disarms itself.
fn oneShotSpec(ns: u64) linux.itimerspec {
    const ts = linux.timespec{
        .sec = @intCast(ns / std.time.ns_per_s),
        .nsec = @intCast(ns % std.time.ns_per_s),
    };
    return .{ .it_interval = .{ .sec = 0, .nsec = 0 }, .it_value = ts };
}

fn disarmTimer(fd: posix.fd_t) void {
    const zero = linux.timespec{ .sec = 0, .nsec = 0 };
    const spec = linux.itimerspec{ .it_interval = zero, .it_value = zero };
    _ = linux.timerfd_settime(fd, .{}, &spec, null);
}

/// Drain a readable timerfd/signalfd so epoll (level-triggered) stops reporting it.
fn drainFd(fd: posix.fd_t) void {
    var buffer: [256]u8 = undefined;
    _ = posix.read(fd, &buffer) catch {};
}
