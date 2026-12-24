#!/usr/bin/env bash
set -euo pipefail

# Restore a previous uuremote-server binary and drop-in configuration created by
# scripts/install-inproc-vaapi.sh.

STATE_ROOT="${XDG_STATE_HOME:-$HOME/.local/state}/uu-remote-linux-setup"
BIN_DST="$HOME/.local/bin/uuremote-server"
DROPIN_DST="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user/uuremote-native.service.d/25-wayland-inproc-vaapi.conf"

BACKUP_DIR=""
LIST_ONLY="0"
DRY_RUN="0"
NO_RESTART="0"

usage() {
  cat <<'EOF'
Usage: ./scripts/rollback.sh [options]

Restore the prior uuremote-server binary and remove (or restore) the
25-wayland-inproc-vaapi.conf drop-in from a saved backup directory.

Options:
  --list               List available inproc-vaapi backup directories and exit
  --backup <dir>       Specific backup directory to restore (default: latest)
  --no-restart         Restore files without restarting uuremote-native.service
  --dry-run            Show what would be restored without making changes
  -h, --help           Show this help message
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
    --list)
      LIST_ONLY="1"
      shift
      ;;
    --backup)
      [ "$#" -ge 2 ] || die "--backup requires a directory path"
      BACKUP_DIR="$2"
      shift 2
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
  die "Run as your normal desktop user, not root."
fi

if [ "$LIST_ONLY" = "1" ]; then
  if [ ! -d "$STATE_ROOT" ]; then
    info "No backup state directory found at $STATE_ROOT"
    exit 0
  fi
  find "$STATE_ROOT" -maxdepth 1 -mindepth 1 -type d -name 'inproc-vaapi-*' | sort -r
  exit 0
fi

if [ -z "$BACKUP_DIR" ]; then
  [ -d "$STATE_ROOT" ] || die "No backup state directory found at $STATE_ROOT"
  BACKUP_DIR="$(find "$STATE_ROOT" -maxdepth 1 -mindepth 1 -type d -name 'inproc-vaapi-*' | sort -r | head -n 1)"
  [ -n "$BACKUP_DIR" ] || die "No inproc-vaapi-* backup found under $STATE_ROOT"
fi

BACKUP_BIN="$BACKUP_DIR/files/.local/bin/uuremote-server"
BACKUP_DROPIN="$BACKUP_DIR/files/.config/systemd/user/uuremote-native.service.d/25-wayland-inproc-vaapi.conf"

[ -f "$BACKUP_BIN" ] || die "Backed up binary not found: $BACKUP_BIN"

if [ "$DRY_RUN" = "1" ]; then
  printf '[DRY-RUN] Backup directory: %s\n' "$BACKUP_DIR"
  printf '[DRY-RUN] Would restore: %s -> %s\n' "$BACKUP_BIN" "$BIN_DST"
  if [ -f "$BACKUP_DROPIN" ]; then
    printf '[DRY-RUN] Would restore prior drop-in: %s -> %s\n' "$BACKUP_DROPIN" "$DROPIN_DST"
  else
    printf '[DRY-RUN] Would remove drop-in: %s\n' "$DROPIN_DST"
  fi
  printf '[DRY-RUN] Reload systemd user daemon; restart service: %s\n' "$([ "$NO_RESTART" = "0" ] && echo yes || echo no)"
  exit 0
fi

info "Restoring uuremote-server from $BACKUP_BIN ..."
install -Dm755 "$BACKUP_BIN" "$BIN_DST.new"
mv -f "$BIN_DST.new" "$BIN_DST"

if [ -f "$BACKUP_DROPIN" ]; then
  info "Restoring prior drop-in $DROPIN_DST ..."
  mkdir -p "$(dirname "$DROPIN_DST")"
  cp -a "$BACKUP_DROPIN" "$DROPIN_DST"
else
  info "Removing $DROPIN_DST ..."
  rm -f "$DROPIN_DST"
fi

systemctl --user daemon-reload

if [ "$NO_RESTART" = "0" ]; then
  info "Restarting uuremote-native.service ..."
  systemctl --user restart uuremote-native.service
  sleep 3
  systemctl --user show uuremote-native.service -p ActiveState -p SubState -p MainPID -p NRestarts
fi

info "Rollback complete."
