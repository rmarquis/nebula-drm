# nebula-drm

DRM-based color temperature tool with solar position calculation, as a stopgap until COSMIC DE implements native gamma control.

## Purpose

COSMIC DE does not yet implement the `wlr-gamma-control-unstable-v1` Wayland protocol (tracked at [pop-os/cosmic-comp#2059](https://github.com/pop-os/cosmic-comp/issues/2059)). Until it does, tools like wlsunset and gammastep cannot control color temperature from within a COSMIC session. Redshift is X11-only and does not apply on Wayland at all.

nebula-drm works around this by manipulating DRM gamma tables directly via libdrm, before the compositor acquires DRM master. It applies a color temperature to all active displays based on the current UTC time and your geographic position, transitioning smoothly between day and night temperatures across civil twilight (solar elevation −6° to +6°). It is designed to run once at boot, before the display manager starts, and the gamma setting persists for the duration of the session since COSMIC does not reset gamma tables it does not manage.

**Once `wlr-gamma-control-unstable-v1` is implemented in cosmic-comp, nebula-drm will be obsolete.** At that point, switch to wlsunset or gammastep for proper in-session color temperature management with smooth transitions.

## Requirements

- [Zig](https://ziglang.org/) 0.17+ (build only)
- libdrm

## Build

```sh
zig build -Doptimize=ReleaseSafe
```

The binary is output to `zig-out/bin/nebula-drm`.

## Usage

```
nebula-drm -l LAT:LON -t DAY:NIGHT [-b DAY:NIGHT] [-d CARD] [-v]

  -l LAT:LON      Location in decimal degrees (e.g. 47.37:8.54)
  -t DAY:NIGHT    Color temperatures in Kelvin, 1000–25000 (e.g. 6500:4500)
  -b DAY:NIGHT    Brightness multipliers 0.1–1.0 (default: 1.0:0.8)
  -d CARD         DRM card index (default: auto-detect)
  -v              Verbose output
```

The tool must run before the display manager. Running it inside an active compositor session will fail because the compositor holds DRM master.

## Mid-session refresh

The gamma setting applied at boot reflects the solar position at that time. If the session runs across a day/night transition, the setting will be stale.

To refresh mid-session, switch to a text console (the compositor releases DRM master on VT switch), restart the service, then switch back:

1. `Ctrl+Alt+F2`
2. `sudo systemctl restart nebula-drm`
3. `Ctrl+Alt+F1`

The service re-reads `/etc/nebula-drm.conf` and recomputes the temperature from the current time. The updated gamma persists after switching back to the graphical session.

The text console must be a plain getty (the kernel console). KMS-based consoles such as kmscon draw through DRM and hold DRM master while their VT is active, so the restart fails with `MasterUnavailable` (`drmSetMaster failed: BUSY`). If `autovt@.service` points to kmscon, start a getty on a spare VT and refresh from there:

```sh
sudo systemctl start getty@tty3   # then Ctrl+Alt+F3
```

## Manual Installation

### Binary

```sh
install -Dm755 zig-out/bin/nebula-drm /usr/local/bin/nebula-drm
```

### Configuration

```sh
install -Dm644 nebula-drm.conf /etc/nebula-drm.conf
```

Edit `/etc/nebula-drm.conf` to set your location and temperatures:

```sh
# Geographic position in decimal degrees (latitude:longitude)
NEBULA_LOCATION=47.37:8.54

# Color temperatures in Kelvin (day:night)
NEBULA_TEMP=6500:4500

# Brightness multipliers (day:night), 0.1 to 1.0
NEBULA_BRIGHTNESS=1.0:0.8

# DRM card index to use (leave empty for auto-detect)
# NEBULA_CARD=1
```

### systemd Service

```sh
install -Dm644 systemd/nebula-drm.service \
    /etc/systemd/system/nebula-drm.service
```

The unit orders itself before `display-manager.service`, the alias installed by every display manager (cosmic-greeter, greetd, GDM, SDDM, …), and before `systemd-user-sessions.service`, which every login service (getty, KMS consoles such as kmscon) waits for, so no extra configuration is needed.

Enable and start:

```sh
systemctl enable --now nebula-drm
```

## How it works

1. Computes the current solar elevation angle from latitude, longitude, and UTC time using the NOAA solar position algorithm.
2. Derives a blend factor from the elevation: 0.0 (night) at −6° and below, 1.0 (day) at +6° and above, linear in between.
3. Interpolates between the night and day Kelvin values and converts the result to RGB gamma multipliers using the Tanner Helland approximation.
4. Applies a 16-bit gamma LUT to all active CRTCs on the selected DRM card via `drmModeCrtcSetGamma`. If no usable card is found yet (the GPU driver may still be loading at boot), it retries for up to 10 seconds.

## License

MIT
