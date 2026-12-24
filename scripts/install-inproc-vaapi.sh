#!/usr/bin/env bash
set -euo pipefail

# Build and deploy VallierDev/uu-remote-linux uuremote-server with native
# Hyprland/wlroots DMA-BUF -> in-process VA-API zero-CPU-copy encoding on Omarchy/Arch.
#
# Credits:
#   Upstream project: https://github.com/VallierDev/uu-remote-linux (GPL-3.0)
#   Native Wayland DMA-BUF in-process VAAPI & AMD GBM fixes: @ferstar, @Infinifar, @KremeCN

UPSTREAM_REPO="https://github.com/VallierDev/uu-remote-linux.git"
UPSTREAM_API_LATEST="https://api.github.com/repos/VallierDev/uu-remote-linux/releases/latest"

TAG="v0.2.87"
DEVICE="/dev/dri/renderD128"
GOP_SECONDS="2"
VAAPI_BUFFER_MS="250"
DYNAMIC_FPS="1"
SKIP_PROBE="0"
NO_RESTART="0"
DRY_RUN="0"

usage() {
  cat <<'EOF'
Usage: ./scripts/install-inproc-vaapi.sh [options]

Build VallierDev/uu-remote-linux uuremote-server with --features wayland,portal,inproc-av,
verify native DMA-BUF zero-CPU-copy VA-API capture on your GPU, back up your existing
binary/config, install atomically, and restart uuremote-native.service with auto-rollback.

Options:
  --tag <tag|latest>     Upstream release tag to build (default: v0.2.87)
  --device <path>        DRI render node for VA-API & GBM (default: /dev/dri/renderD128)
  --gop <seconds>        UU_VIDEO_GOP_SECONDS value, 1-10 (default: 2)
  --buffer-ms <ms>       UU_VAAPI_BUFFER_MS value, 10-1000 (default: 250)
  --no-dynamic-fps       Set UU_WAYLAND_DYNAMIC_FPS=0 (fixed FPS instead of damage-driven)
  --skip-probe           Skip the pre-install desktop-video-probe GPU check
  --no-restart           Install binary and drop-in without restarting uuremote-native.service
  --dry-run              Check prerequisites and print planned actions without changing anything
  -h, --help             Show this help message
EOF
}

die() {
  printf '[ERROR] %s\n' "$*" >&2
  exit 1
}

info() {
  printf '[INFO] %s\n' "$*"
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --tag)
      [ "$#" -ge 2 ] || die "--tag requires an argument"
      TAG="$2"
      shift 2
      ;;
    --device)
      [ "$#" -ge 2 ] || die "--device requires an argument"
      DEVICE="$2"
      shift 2
      ;;
    --gop)
      [ "$#" -ge 2 ] || die "--gop requires an argument"
      GOP_SECONDS="$2"
      shift 2
      ;;
    --buffer-ms)
      [ "$#" -ge 2 ] || die "--buffer-ms requires an argument"
      VAAPI_BUFFER_MS="$2"
      shift 2
      ;;
    --no-dynamic-fps)
      DYNAMIC_FPS="0"
      shift
      ;;
    --skip-probe)
      SKIP_PROBE="1"
      shift
      ;;
    --no-restart)
      NO_RESTART="1"
      shift
      ;;
    --dry-run)
      DRY_RUN="1"
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      die "Unknown option: $1 (see --help)"
      ;;
  esac
done

if [ "$(id -u)" -eq 0 ]; then
  die "Run as your normal desktop user, not root (uuremote-native.service is a user service)."
fi

if ! [[ "$GOP_SECONDS" =~ ^[0-9]+$ ]] || [ "$GOP_SECONDS" -lt 1 ] || [ "$GOP_SECONDS" -gt 10 ]; then
  die "--gop must be an integer between 1 and 10 (got: $GOP_SECONDS)"
fi

if ! [[ "$VAAPI_BUFFER_MS" =~ ^[0-9]+$ ]] || [ "$VAAPI_BUFFER_MS" -lt 10 ] || [ "$VAAPI_BUFFER_MS" -gt 1000 ]; then
  die "--buffer-ms must be an integer between 10 and 1000 (got: $VAAPI_BUFFER_MS)"
fi

if [ ! -r "$DEVICE" ] || [ ! -w "$DEVICE" ]; then
  die "Render node $DEVICE is missing or not readable/writable by $(id -un)."
fi

check_prerequisites() {
  local missing_cmds=()
  for cmd in git cargo rustc pkg-config gcc install systemctl; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
      missing_cmds+=("$cmd")
    fi
  done
  if [ "$SKIP_PROBE" = "0" ] && ! command -v ffprobe >/dev/null 2>&1; then
    missing_cmds+=("ffprobe")
  fi
  if [ "$TAG" = "latest" ] && ! command -v curl >/dev/null 2>&1; then
    missing_cmds+=("curl")
  fi
  if [ "${#missing_cmds[@]}" -gt 0 ]; then
    die "Missing required commands: ${missing_cmds[*]}"
  fi

  local missing_pkgs=()
  for pc in libpulse libpulse-simple opus x264 gbm libdrm wayland-client libva libva-drm; do
    if ! pkg-config --exists "$pc" 2>/dev/null; then
      missing_pkgs+=("$pc")
    fi
  done
  if [ "${#missing_pkgs[@]}" -gt 0 ]; then
    printf '[ERROR] Missing pkg-config libraries: %s\n' "${missing_pkgs[*]}" >&2
    printf 'On Arch/Omarchy, install missing packages with:\n' >&2
    printf '  sudo pacman -S --needed base-devel rust git pkgconf libpulse opus x264 mesa libdrm wayland libva ffmpeg\n' >&2
    exit 1
  fi
}

resolve_tag() {
  if [ "$TAG" = "latest" ]; then
    info "Resolving latest upstream release tag..."
    TAG="$(curl -fsSL "$UPSTREAM_API_LATEST" | python3 -c 'import sys, json; print(json.load(sys.stdin)["tag_name"])')"
    [ -n "$TAG" ] || die "Failed to resolve latest upstream tag"
  fi
  info "Target upstream tag: $TAG"
}

check_prerequisites
resolve_tag

BIN_DST="$HOME/.local/bin/uuremote-server"
DROPIN_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user/uuremote-native.service.d"
DROPIN_DST="$DROPIN_DIR/25-wayland-inproc-vaapi.conf"
STATE_ROOT="${XDG_STATE_HOME:-$HOME/.local/state}/uu-remote-linux-setup"
BACKUP_DIR="$STATE_ROOT/inproc-vaapi-$(date +%Y%m%d-%H%M%S)"

if [ "$DRY_RUN" = "1" ]; then
  cat <<EOF
[DRY-RUN] All prerequisites passed. Planned actions:
  1. Clone $UPSTREAM_REPO at tag $TAG into a temporary directory
  2. Build: cargo build --release --locked --bin uuremote-server --features wayland,portal,inproc-av
  3. GPU probe: verify pipeline=in-process and zero_cpu_copy=true on $DEVICE (skip=$SKIP_PROBE)
  4. Back up existing binary & configs to: $BACKUP_DIR
  5. Atomically install binary to: $BIN_DST
  6. Write systemd user drop-in: $DROPIN_DST
     - UU_VAAPI_DEVICE=$DEVICE
     - UU_WAYLAND_DMABUF_DEVICE=$DEVICE
     - UU_WAYLAND_DMABUF=1
     - UU_WAYLAND_VAAPI_INPROC=1
     - UU_WAYLAND_DYNAMIC_FPS=$DYNAMIC_FPS
     - UU_VIDEO_GOP_SECONDS=$GOP_SECONDS
     - UU_VAAPI_BUFFER_MS=$VAAPI_BUFFER_MS
  7. Reload systemd user daemon and restart uuremote-native.service (no_restart=$NO_RESTART)
     with automatic rollback if ActiveState != active or NRestarts != 0
EOF
  exit 0
fi

TMP_ROOT="$(mktemp -d /tmp/omarchy-uu-remote-build.XXXXXX)"
cleanup() {
  rm -rf -- "$TMP_ROOT"
}
trap cleanup EXIT

info "Cloning $UPSTREAM_REPO ($TAG) into $TMP_ROOT/src ..."
git clone --depth 1 --branch "$TAG" "$UPSTREAM_REPO" "$TMP_ROOT/src"
COMMIT_SHA="$(git -C "$TMP_ROOT/src" rev-parse HEAD)"
info "Checked out commit: $COMMIT_SHA"

info "Building uuremote-server with --features wayland,portal,inproc-av ..."
CARGO_TARGET_DIR="$TMP_ROOT/target" \
  cargo build --manifest-path "$TMP_ROOT/src/Cargo.toml" \
  --release --locked --bin uuremote-server \
  --features wayland,portal,inproc-av

BUILT_BIN="$TMP_ROOT/target/release/uuremote-server"
[ -x "$BUILT_BIN" ] || die "Expected built binary not found at $BUILT_BIN"

if [ "$SKIP_PROBE" = "0" ]; then
  if [ -z "${WAYLAND_DISPLAY:-}" ]; then
    die "WAYLAND_DISPLAY is unset; run inside your Hyprland session or pass --skip-probe."
  fi
  PROBE_OUT="$TMP_ROOT/probe.h264"
  info "Running GPU DMA-BUF zero-copy probe on $DEVICE ..."
  PROBE_LOG="$(
    RUST_LOG=info \
    UU_DESKTOP_BACKEND=wayland \
    UU_VIDEO_ENCODER=vaapi \
    UU_VIDEO_CODEC=h264 \
    UU_VAAPI_DEVICE="$DEVICE" \
    UU_WAYLAND_DMABUF_DEVICE="$DEVICE" \
    UU_WAYLAND_DMABUF=1 \
    UU_WAYLAND_VAAPI_INPROC=1 \
    UU_WAYLAND_DYNAMIC_FPS="$DYNAMIC_FPS" \
    UU_VIDEO_GOP_SECONDS="$GOP_SECONDS" \
    UU_VAAPI_BUFFER_MS="$VAAPI_BUFFER_MS" \
    UU_WAYLAND_FPS=30 \
    UU_PROBE_FPS=30 \
    UU_PROBE_QUALITY=2 \
    UU_PROBE_FRAMES=15 \
    timeout 20 "$BUILT_BIN" desktop-video-probe "$PROBE_OUT" 2>&1
  )" || {
    printf '%s\n' "$PROBE_LOG" >&2
    die "desktop-video-probe failed; aborting before touching installed service."
  }
  printf '%s\n' "$PROBE_LOG"
  printf '%s\n' "$PROBE_LOG" | grep -q 'pipeline=in-process' || die "Probe did not confirm pipeline=in-process"
  printf '%s\n' "$PROBE_LOG" | grep -q 'zero_cpu_copy=true' || die "Probe did not confirm zero_cpu_copy=true"
  [ -s "$PROBE_OUT" ] || die "Probe output file is empty"
  ffprobe -v error -select_streams v:0 -show_entries stream=codec_name,width,height,pix_fmt -of csv=p=0 "$PROBE_OUT" >/dev/null \
    || die "ffprobe failed to parse encoded probe stream"
  info "GPU DMA-BUF zero-copy probe passed."
fi

info "Backing up existing installation files to $BACKUP_DIR ..."
mkdir -p "$BACKUP_DIR/files"
chmod 700 "$BACKUP_DIR"

HAD_PRIOR_DROPIN="0"
[ -e "$DROPIN_DST" ] && HAD_PRIOR_DROPIN="1"

for rel in \
  .local/bin/uuremote-server \
  .config/systemd/user/uuremote-native.service \
  .config/systemd/user/uuremote-native.service.d/20-omarchy-uu.conf \
  .config/systemd/user/uuremote-native.service.d/25-wayland-inproc-vaapi.conf \
  .config/systemd/user/uuremote-native.service.d/30-wallpaper-privacy.conf \
  .config/uuremote/host_settings.json
do
  if [ -e "$HOME/$rel" ]; then
    mkdir -p "$BACKUP_DIR/files/$(dirname "$rel")"
    cp -a "$HOME/$rel" "$BACKUP_DIR/files/$rel"
  fi
done

info "Installing uuremote-server atomically to $BIN_DST ..."
install -Dm755 "$BUILT_BIN" "$BIN_DST.new"
mv -f "$BIN_DST.new" "$BIN_DST"

info "Writing systemd user drop-in to $DROPIN_DST ..."
mkdir -p "$DROPIN_DIR"
cat > "$DROPIN_DST.new" <<EOF
[Service]
Environment=UU_VAAPI_DEVICE=$DEVICE
Environment=UU_WAYLAND_DMABUF_DEVICE=$DEVICE
Environment=UU_WAYLAND_DMABUF=1
Environment=UU_WAYLAND_VAAPI_INPROC=1
Environment=UU_WAYLAND_DYNAMIC_FPS=$DYNAMIC_FPS
Environment=UU_VIDEO_GOP_SECONDS=$GOP_SECONDS
Environment=UU_VAAPI_BUFFER_MS=$VAAPI_BUFFER_MS
EOF
chmod 644 "$DROPIN_DST.new"
mv -f "$DROPIN_DST.new" "$DROPIN_DST"

systemctl --user daemon-reload

if [ "$NO_RESTART" = "0" ]; then
  info "Restarting uuremote-native.service ..."
  systemctl --user restart uuremote-native.service
  sleep 4

  ACTIVE="$(systemctl --user is-active uuremote-native.service || true)"
  NRESTARTS="$(systemctl --user show uuremote-native.service -p NRestarts --value)"
  if [ "$ACTIVE" != "active" ] || [ "$NRESTARTS" != "0" ]; then
    printf '[ERROR] Service health check failed (Active=%s, NRestarts=%s). Rolling back...\n' "$ACTIVE" "$NRESTARTS" >&2
    if [ -f "$BACKUP_DIR/files/.local/bin/uuremote-server" ]; then
      install -Dm755 "$BACKUP_DIR/files/.local/bin/uuremote-server" "$BIN_DST.new"
      mv -f "$BIN_DST.new" "$BIN_DST"
    fi
    if [ "$HAD_PRIOR_DROPIN" = "1" ] && [ -f "$BACKUP_DIR/files/.config/systemd/user/uuremote-native.service.d/25-wayland-inproc-vaapi.conf" ]; then
      cp -a "$BACKUP_DIR/files/.config/systemd/user/uuremote-native.service.d/25-wayland-inproc-vaapi.conf" "$DROPIN_DST"
    else
      rm -f "$DROPIN_DST"
    fi
    systemctl --user daemon-reload
    systemctl --user restart uuremote-native.service || true
    die "Rolled back to backup at $BACKUP_DIR."
  fi
fi

# Record sanitized manifest (no secrets, tokens, or account configs)
python3 - "$BACKUP_DIR" "$TAG" "$COMMIT_SHA" "$DEVICE" "$GOP_SECONDS" "$VAAPI_BUFFER_MS" "$DYNAMIC_FPS" <<'PY'
import datetime, hashlib, json, pathlib, sys

backup = pathlib.Path(sys.argv[1])
tag, commit, device, gop, buf_ms, dyn_fps = sys.argv[2:8]
home = pathlib.Path.home()

def sha256(p: pathlib.Path):
    return hashlib.sha256(p.read_bytes()).hexdigest() if p.is_file() else None

rels = [
    ".local/bin/uuremote-server",
    ".config/systemd/user/uuremote-native.service.d/25-wayland-inproc-vaapi.conf",
]
files = {
    rel: {
        "before_sha256": sha256(backup / "files" / rel),
        "after_sha256": sha256(home / rel),
    }
    for rel in rels
}
manifest = {
    "timestamp": datetime.datetime.now().astimezone().isoformat(),
    "upstream_repo": "https://github.com/VallierDev/uu-remote-linux",
    "tag": tag,
    "commit": commit,
    "build_features": ["wayland", "portal", "inproc-av"],
    "settings": {
        "device": device,
        "gop_seconds": int(gop),
        "vaapi_buffer_ms": int(buf_ms),
        "dynamic_fps": dyn_fps == "1",
    },
    "files": files,
}
out = backup / "manifest.json"
out.write_text(json.dumps(manifest, indent=2) + "\n")
out.chmod(0o600)
PY

info "Running uuremote-server doctor ..."
"$BIN_DST" doctor || true
info "Done. Backup saved at: $BACKUP_DIR"
info "To roll back later: ./scripts/rollback.sh --backup \"$BACKUP_DIR\""
