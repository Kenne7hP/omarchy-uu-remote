# omarchy-uu-remote

English | [简体中文](README.md)

Zero-CPU-copy hardware encoding build script and systemd user drop-in templates for running [VallierDev/uu-remote-linux](https://github.com/VallierDev/uu-remote-linux) smoothly as a remote host on **Omarchy (Arch Linux + Hyprland / Wayland)**.

> **Disclaimer**: This repository only provides unofficial helper scripts, systemd drop-in templates, and field notes for Omarchy / Arch + Hyprland users. It is **not affiliated with NetEase or UU Remote**, and it does **not** redistribute upstream source code or binaries. All remote desktop capabilities come from the upstream open-source project [VallierDev/uu-remote-linux](https://github.com/VallierDev/uu-remote-linux) (GPL-3.0).

---

## Why This Matters

The default prebuilt release archives of `VallierDev/uu-remote-linux` intentionally omit `--features inproc-av` for broad compatibility. On **Omarchy / Hyprland with AMD iGPUs (VA-API)**, the default external `ffmpeg` pipeline can suffer from two compounding issues:

- **High CPU usage**: Even with `h264_vaapi`, raw 1080p@60fps BGRA frames are piped from `wayland-capture` into an external `ffmpeg` subprocess for software BGRA→NV12 conversion, easily pinning a CPU core (~99% CPU observed).
- **Screen jitter and inconsistent clarity**: Static desktops still push a fixed 60 fps stream with 0.5 s keyframes. Combined with CPU pressure and network jitter, this triggers heavy NACK loss and causes the congestion controller to oscillate bitrate every 4--18 seconds (`8000k → 4000k → 2000k → 1250k → 800k`), killing and restarting the encoder each time. Visually, this feels like constant micro-jitter and sudden resolution drops.

Upstream introduced an opt-in **native Hyprland/wlroots DMA-BUF → in-process VA-API zero-CPU-copy encoder with damage-driven dynamic FPS** in `v0.2.82`, followed by explicit linear GBM allocation fixes for AMD Radeon GPUs in `v0.2.84`. This repository automates building that feature locally from an upstream tag, verifying `zero_cpu_copy=true` on your GPU before touching the live service, backing up your existing binary, and auto-rolling back on any startup failure.

---

## Before & After Measurements

Tested on: ThinkPad T14 (AMD Ryzen 7 PRO 5850U / Cezanne Vega iGPU), Omarchy 4.6.2 (Linux 7.2.15), Hyprland 0.56.2, Mesa 26.3.1, `VallierDev/uu-remote-linux` `v0.2.87`, 1920x1080@60Hz (`scale: 1.5`), H.264 VA-API.

| Metric | Before (Prebuilt + External FFmpeg) | After (Local `wayland,portal,inproc-av`) |
| --- | --- | --- |
| Video pipeline | `wayland-capture` pipe + `ffmpeg` subprocess | `pipeline=in-process`, `dma-buf zero_cpu_copy=true` |
| Audio pipeline | External `ffmpeg` PulseAudio subprocess | `pipeline=in-process opus 48k stereo` |
| Frame pacing | Fixed 60 fps even on idle desktop | `dynamic_fps=true` (~1 Hz idle keepalive, full FPS on motion) |
| Live host CPU | ~102% (`ffmpeg` video 99% + audio 3.2%) | **~0.5%** (zero external `ffmpeg` subprocesses) |
| Bitrate stability | Oscillated `800k--8000k` every 4--18 s with encoder restarts | Steady `8000k`, no encoder restarts or jitter |

> Note: Single-machine real-world observation. Results vary by GPU generation, Mesa driver version, display scaling, and network quality.

---

## Prerequisites

1. `VallierDev/uu-remote-linux` is already installed and signed in for your desktop user, with `uuremote-native.service` configured for Wayland + VA-API (`uuremote-server set-encoder vaapi`, `uuremote-server set-codec h264`).
2. Your user can read/write `/dev/dri/renderD128` and `vainfo` reports VA-API H.264/HEVC encoding support.
3. Build and probe dependencies on Arch / Omarchy:

```bash
sudo pacman -S --needed base-devel rust git pkgconf libpulse opus x264 mesa libdrm wayland libva ffmpeg
```

---

## Quick Start

### 1. Dry-run preflight check (read-only)

```bash
git clone https://github.com/Kenne7hP/omarchy-uu-remote.git
cd omarchy-uu-remote
./scripts/install-inproc-vaapi.sh --dry-run
```

### 2. Build, probe GPU zero-copy, and switch the service

Run as your normal desktop user inside your **Hyprland graphical session** (do not use `sudo`):

```bash
./scripts/install-inproc-vaapi.sh
```

What the script does:

1. Clones `VallierDev/uu-remote-linux` at the target release tag (default: `v0.2.87`, or pass `--tag latest`) into a temporary directory under `/tmp`.
2. Compiles `cargo build --release --locked --bin uuremote-server --features wayland,portal,inproc-av`.
3. Runs `desktop-video-probe` with the new binary **before** touching the installed service, requiring `pipeline=in-process`, `zero_cpu_copy=true`, and a valid `ffprobe` check.
4. Backs up `~/.local/bin/uuremote-server` and existing systemd drop-ins into `~/.local/state/uu-remote-linux-setup/inproc-vaapi-<timestamp>/` with a SHA-256 manifest.
5. Atomically replaces `~/.local/bin/uuremote-server`, installs `~/.config/systemd/user/uuremote-native.service.d/25-wayland-inproc-vaapi.conf`, and restarts `uuremote-native.service`.
6. Verifies `ActiveState=active` and `NRestarts=0`; automatically rolls back to the backup if the health check fails.

### 3. Useful options

```bash
# Build the latest upstream release tag
./scripts/install-inproc-vaapi.sh --tag latest

# Select a different DRI render node on multi-GPU systems
./scripts/install-inproc-vaapi.sh --device /dev/dri/renderD129

# Install files without restarting uuremote-native.service right away
./scripts/install-inproc-vaapi.sh --no-restart
```

### 4. Optional: Switch to HEVC (H.265) hardware encoding

Once H.264 is confirmed stable and `vainfo` lists `VAProfileHEVCMain`, you can switch to HEVC for sharper text at the same bitrate:

```bash
uuremote-server set-codec h265
# Revert anytime if an older viewer has issues:
uuremote-server set-codec h264
```

---

## Verification

After reconnecting from your viewer, confirm the in-process zero-copy path is active:

```bash
uuremote-server doctor
journalctl --user -u uuremote-native.service -n 50 --no-pager | grep -E 'pipeline=|zero_cpu_copy|Desktop encoder:'
```

Expected lines:

- `build features         wayland, portal, inproc-av`
- `Native Wayland VAAPI pipeline=dma-buf zero_cpu_copy=true ... dynamic_fps=true`
- `Desktop audio pipeline=in-process opus 48k stereo`

---

## Rollback

Restore your previous prebuilt binary and remove the drop-in anytime:

```bash
# List saved backups
./scripts/rollback.sh --list

# Preview rollback actions
./scripts/rollback.sh --dry-run

# Restore the latest backup
./scripts/rollback.sh
```

---

## Repository Layout

- `scripts/install-inproc-vaapi.sh`: Build from upstream tag, run GPU DMA-BUF probe, back up, install atomically, and restart with auto-rollback
- `scripts/rollback.sh`: One-command restore from saved backups
- `systemd/25-wayland-inproc-vaapi.conf`: Reference systemd user drop-in template
- `README.md` / `README.en.md`: Chinese and English documentation

---

## Credits

All core remote desktop protocol, Wayland capture, and in-process hardware encoding engineering belongs to the upstream community:

- **[VallierDev/uu-remote-linux](https://github.com/VallierDev/uu-remote-linux)** (GPL-3.0): Unofficial native Linux host & viewer, Wayland backend, and in-process encoding architecture.
- **[@ferstar](https://github.com/ferstar)**: Native Hyprland/wlroots DMA-BUF → in-process VA-API zero-CPU-copy pipeline and damage-driven dynamic FPS (upstream PR `#154`, `v0.2.82`; see [`docs/wayland-vaapi.md`](https://github.com/VallierDev/uu-remote-linux/blob/v0.2.87/docs/wayland-vaapi.md)).
- **[@Infinifar](https://github.com/Infinifar)**: Explicit linear GBM modifier allocation for AMD Radeon GPUs (PR `#299`), live multi-monitor hotplug, Omarchy integration, and upgrade status checks (`v0.2.80`, `v0.2.84`).
- **[@KremeCN](https://github.com/KremeCN)**: Live Wayland multi-monitor hotplug and Hyprland portrait capture (PR `#298` / `#301`, `v0.2.84`).
- The **[Omarchy](https://omarchy.org/)** and **[Hyprland](https://hypr.land/)** communities.

---

## License

Scripts and configuration templates in this repository are licensed under the [MIT License](LICENSE). The upstream software [VallierDev/uu-remote-linux](https://github.com/VallierDev/uu-remote-linux) built by these scripts remains under its original **GPL-3.0** license.
