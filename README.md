# asahi-brightness-zig

Auto-brightness daemon for Apple Silicon laptops (M1/M2/M3) on Linux. Reads the
AOP ambient light sensor via IIO sysfs, drives **both display and keyboard**
backlights along per-channel curves, and stays out of the way of manual changes
and idle daemons.

Compositor-agnostic: idle hand-off works under any Wayland compositor that
implements `ext-idle-notify-v1` (niri, Hyprland, sway, KDE, …).

## Design

A single-threaded **epoll reactor** — no async runtime, no worker threads, no
external dependencies. Every wait condition is a file descriptor handed to one
`epoll_wait`:

| fd | purpose |
|----|---------|
| `timerfd` | sensor poll (`poll_interval_ms`) |
| `timerfd` | ramp stepper (shared by both channels) |
| `timerfd` | one-shot pause expiry |
| `timerfd` | one-shot resume-grace expiry |
| `signalfd` | SIGINT/SIGTERM → clean shutdown |
| unix socket | IPC listener (status/pause/resume/nudge) |
| unix socket | Wayland connection (`ext-idle-notify-v1`, hand-rolled wire client) |

One thread owns all state, so manual override / pause / idle / nudge are plain
struct fields the IPC and Wayland handlers mutate directly. Stripped ReleaseSafe
binary is ~590 KB.

## Behaviour

- Polls `in_illuminance_input` from the `aop-sensors-als` IIO device (auto-discovered by name).
- Smooths lux with an EMA filter; only retargets when the change crosses a per-channel hysteresis band.
- Maps lux → backlight percent via configurable piecewise-linear curves; the keyboard channel has a hard `cutoff_lux` above which it is forced to 0.
- Transitions ease in via a smooth ramp (~`ramp_duration_ms`), interleaved across both channels.
- **Manual override (per channel):** an external write to a backlight (waybar slider, `brightnessctl`, function keys) pauses auto-control for that channel for `override_timeout_s`, or until ambient lux drifts past `override_lux_drift_pct` from where the override began.
- **Idle hand-off:** while the compositor reports the seat idle, the daemon stops writing so your idle daemon (`hypridle`/`swayidle`) owns the screen; on resume it waits `idle_resume_grace_ms` before resuming control.

## Requirements

- **Zig 0.16.0** (the build enforces this via `minimum_zig_version`).
- An Apple Silicon laptop on Linux (Asahi) with the AOP ALS exposed in IIO sysfs.

## Build & run

```sh
zig build              # → zig-out/bin/asahi-brightness-zig
zig build run          # run the daemon in the foreground
zig build test         # unit tests
```

## Install / deploy

```sh
zig build deploy
```

This builds a stripped ReleaseSafe binary and installs:

- the binary → `~/.local/bin/asahi-brightness-zig`
- a systemd **user** unit → `~/.config/systemd/user/asahi-brightness-zig.service`
- a backlight udev rule → `/etc/udev/rules.d/99-asahi-brightness.rules` (needs `sudo`; makes the sysfs nodes group-writable for the `video` group)

then reloads systemd/udev and restarts the service if it was already running.
Enable it (auto-starts on login; `Conflicts=` prevents two brightness daemons
running at once):

```sh
systemctl --user enable --now asahi-brightness-zig.service
journalctl --user -u asahi-brightness-zig -f
```

## CLI

```
asahi-brightness-zig            # run the daemon (default)
asahi-brightness-zig status     # print lux, per-channel %, paused/idle/override flags, nudge
asahi-brightness-zig pause [N]   # pause both channels for N seconds (0 = until resume)
asahi-brightness-zig resume      # clear pause + overrides
asahi-brightness-zig nudge ±N    # bias the display curve by N% (clamped ±50)
asahi-brightness-zig dump-config # print the resolved configuration as ZON
asahi-brightness-zig --config PATH <cmd>   # use an explicit config file
```

`nudge` is a **transient** in-memory bias — it does not persist across daemon
restarts (by design). The CLI talks to the running daemon over a Unix socket at
`$XDG_RUNTIME_DIR/asahi-brightness-zig.sock`.

## Config

ZON, at `$XDG_CONFIG_HOME/asahi-brightness-zig/config.zon` (default
`~/.config/asahi-brightness-zig/config.zon`). On first run the daemon writes the
defaults there so you have a file to edit; pass `--config PATH` to override.
See [`config.example.zon`](config.example.zon) for the full format:

```zig
.{
    .poll_interval_ms = 250,
    .ema_alpha = 0.2,
    .display = .{
        .device = "apple-panel-bl",
        .class = "backlight",
        .min_pct = 5,
        .curve = .{ .{ .lux = 0, .pct = 5 }, .{ .lux = 600, .pct = 80 }, .{ .lux = 2000, .pct = 100 } },
    },
    // .keyboard = .{ … class = "leds", cutoff_lux = 150, … },
}
```

The curve is piecewise-linear; lux outside its range clamps to the first/last
point. `min_pct` is a floor (useful on OLED to avoid a fully black panel).

## License

MIT
