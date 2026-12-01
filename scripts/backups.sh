#!/bin/bash
# Backups for the Minecraft server in /opt/minecraft/server
#
# Usage (always with sudo):
#   sudo bash backups.sh create              # create a backup
#   sudo bash backups.sh list                # list backups
#   sudo bash backups.sh restore <file>      # roll back to a backup
#
# Optional S3 copy (the bucket name is NOT stored in the repo):
#   sudo S3_BUCKET=my-bucket bash backups.sh create

# ============================ CONFIGURATION ============================
SERVER_DIR=/opt/minecraft/server
BACKUP_DIR=/opt/minecraft/backups
KEEP_BACKUPS=5                  # how many backups to keep (oldest are deleted)
S3_BUCKET="${S3_BUCKET:-}"      # optional: copy each backup to S3 (needs an IAM role on the instance)
S3_PREFIX="minecraft/"          # key prefix inside the bucket
BOOT_TIMEOUT=240                # seconds to wait for the server to log "Done"
# =======================================================================

set -u
WAS_RUNNING=0

die() { echo "ERROR: $*" >&2; exit 1; }
[ "$(id -u)" -eq 0 ] || die "Run with sudo"
[ -d "$SERVER_DIR" ] || die "$SERVER_DIR does not exist"

# Only stops the server if it was running, so this can be called from another script
# that already stopped it without this one starting it back up.
stop_server() {
  if systemctl is-active --quiet minecraft; then
    WAS_RUNNING=1
    echo ">> Stopping the server (saves the world)"
    systemctl stop minecraft   # SIGTERM: Minecraft saves and exits cleanly. Don't use ./stop (kill -9)
  fi
}

start_server() {
  [ "$WAS_RUNNING" -eq 1 ] || { echo ">> The server was off; not starting it."; return 0; }
  local since t=0
  since=$(date '+%Y-%m-%d %H:%M:%S')
  echo ">> Starting the server"
  systemctl start minecraft
  while [ "$t" -lt "$BOOT_TIMEOUT" ]; do
    sleep 5; t=$((t + 5))
    if journalctl -u minecraft --since "$since" --no-pager 2>/dev/null | grep -q 'Done ('; then
      echo ">> Server is up after ~${t}s"; return 0
    fi
    systemctl is-active --quiet minecraft || break
  done
  echo "!! The server did not reach 'Done' (crash or slow start)."
  echo "   Check: sudo journalctl -u minecraft -n 80 --no-pager"
  return 1
}

cmd_create() {
  mkdir -p "$BACKUP_DIR"
  stop_server
  local avail_mb size_mb file
  size_mb=$(du -sm "$SERVER_DIR" | cut -f1)
  avail_mb=$(df -m --output=avail "$BACKUP_DIR" | tail -1 | tr -d ' ')
  [ "$avail_mb" -gt "$((size_mb * 2))" ] || { start_server; die "Not enough disk: server=${size_mb}MB, free=${avail_mb}MB"; }

  file="$BACKUP_DIR/server_$(date +%Y%m%d_%H%M%S).tar.gz"
  echo ">> Backup -> $file (${size_mb}MB uncompressed)"
  tar czf "$file" --exclude='server/logs' --exclude='server/crash-reports' \
      -C "$(dirname "$SERVER_DIR")" "$(basename "$SERVER_DIR")" || { rm -f "$file"; start_server; die "Backup failed"; }
  tar tzf "$file" >/dev/null || { rm -f "$file"; start_server; die "The backup is corrupt"; }
  chmod 600 "$file"

  # Rotate: keep only the newest KEEP_BACKUPS
  ls -1t "$BACKUP_DIR"/server_*.tar.gz 2>/dev/null | tail -n +$((KEEP_BACKUPS + 1)) | xargs -r rm -f

  if [ -n "$S3_BUCKET" ]; then
    if command -v aws >/dev/null; then
      if aws s3 cp "$file" "s3://$S3_BUCKET/$S3_PREFIX"; then
        echo ">> Copied to S3"
      else
        echo "!! S3 copy failed (check the instance IAM role and the bucket name). The local backup is intact."
      fi
    else
      echo "!! S3_BUCKET is set but the aws CLI is not installed; skipping the S3 copy."
    fi
  fi
  echo ">> Backup OK ($(du -h "$file" | cut -f1))"
  echo "   Restore: sudo bash $0 restore $file"
  start_server
}

cmd_list() {
  echo ">> Backups in $BACKUP_DIR"
  ls -lht "$BACKUP_DIR"/server_*.tar.gz 2>/dev/null || echo "   (none)"
  df -h "$BACKUP_DIR" | tail -1 | awk '{print "   Disk: "$4" free of "$2}'
}

cmd_restore() {
  local f="${1:-}"
  [ -f "$f" ] || die "Usage: $0 restore <file.tar.gz>  (see: $0 list)"
  tar tzf "$f" >/dev/null || die "Invalid backup"
  stop_server
  local aside="${SERVER_DIR}.broken_$(date +%Y%m%d_%H%M%S)"
  echo ">> Moving the current state to $aside"
  mv "$SERVER_DIR" "$aside" || die "Could not move $SERVER_DIR"
  if ! tar xzf "$f" -C "$(dirname "$SERVER_DIR")"; then
    # Roll back so the server is not left without files
    rm -rf "$SERVER_DIR"
    mv "$aside" "$SERVER_DIR"
    start_server
    die "Extraction failed (the previous state was put back)"
  fi
  chown -R minecraft:minecraft "$SERVER_DIR"
  WAS_RUNNING=1
  start_server
  echo ">> If everything is fine, delete $aside to free disk space."
}

case "${1:-}" in
  create)  cmd_create ;;
  list)    cmd_list ;;
  restore) shift; cmd_restore "${1:-}" ;;
  *)       sed -n '2,10p' "$0" ;;
esac
