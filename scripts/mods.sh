#!/bin/bash
# Mod manager for a Fabric server already installed in /opt/minecraft/server
# (run install-fabric.sh first). Requires backups.sh in the same folder; it runs
# automatically before installing anything.
#
# Usage (always with sudo):
#   sudo ./mods.sh add <mod> [<mod> ...]    # backup + install mods + restart
#   sudo ./mods.sh list                     # installed mods, sizes and RAM
#   sudo ./mods.sh clientpack               # zip with the mods for the players
# Backups/restore: sudo ./backups.sh create|list|restore
#
# <mod> can be:
#   - a Modrinth slug          ->  chatimage
#   - a name (searched)        ->  "Sophisticated Backpacks"
#   - a local .jar             ->  /home/ec2-user/ftb-teams-fabric-2101.1.10.jar
#   - a direct URL to a .jar   ->  https://.../mod.jar
# Required Modrinth dependencies are downloaded automatically.
# Client-only mods are skipped (they must not go on the server).

# ============================ CONFIGURATION ============================
MC_VERSION="${MC_VERSION:-1.21.1}"   # install-fabric.sh passes its own value through the environment
SERVER_DIR=/opt/minecraft/server
BOOT_TIMEOUT=240          # seconds to wait for the server to log "Done"
# =======================================================================

set -u
MODS_DIR=$SERVER_DIR/mods
UA="minecraft-ec2-mods-script"
API="https://api.modrinth.com/v2"
INSTALLED=""
WAS_RUNNING=0
BACKUP_SCRIPT="$(dirname "$(readlink -f "$0")")/backups.sh"

die() { echo "ERROR: $*" >&2; exit 1; }
[ "$(id -u)" -eq 0 ] || die "Run with sudo"
[ -d "$SERVER_DIR" ] || die "$SERVER_DIR does not exist"
[ -f "$BACKUP_SCRIPT" ] || die "Missing $BACKUP_SCRIPT (keep it next to this script)"
for c in curl jq wget tar; do command -v "$c" >/dev/null || dnf install -y "$c" >/dev/null; done

# ---------------------------- server ----------------------------
stop_server() {
  if systemctl is-active --quiet minecraft; then
    WAS_RUNNING=1
    echo ">> Stopping the server (saves the world)"
    systemctl stop minecraft   # SIGTERM: saves and exits cleanly. Don't use ./stop (kill -9)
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
  echo "   Check:    sudo journalctl -u minecraft -n 80 --no-pager"
  echo "   Roll back: sudo $BACKUP_SCRIPT list   and then   restore <file>"
  return 1
}

# ---------------------------- Modrinth ----------------------------
mr() { curl -fsS -A "$UA" "$@"; }

scan_installed() {
  # Identify by hash which Modrinth projects are already in mods/ (avoids duplicate jars)
  local hashes
  hashes=$(sha1sum "$MODS_DIR"/*.jar 2>/dev/null | awk '{print $1}' | jq -R . | jq -sc .)
  [ "$hashes" = "[]" ] && return 0
  INSTALLED=$(mr -H 'Content-Type: application/json' \
      -d "{\"hashes\":$hashes,\"algorithm\":\"sha1\"}" "$API/version_files" 2>/dev/null \
      | jq -r '.[].project_id' 2>/dev/null)
}

resolve_project() {
  local q="$1" enc pid
  enc=$(jq -rn --arg s "$q" '$s|@uri')
  pid=$(mr "$API/project/$enc" 2>/dev/null | jq -r '.id // empty')      # exact slug or id
  if [ -z "$pid" ]; then                                                 # otherwise search by name
    pid=$(mr -G "$API/search" \
          --data-urlencode "query=$q" \
          --data-urlencode 'facets=[["project_type:mod"],["categories:fabric"]]' \
          --data-urlencode 'limit=10' 2>/dev/null \
      | jq -r --arg n "$q" '([.hits[] | select(.title | ascii_downcase == ($n | ascii_downcase))][0]
                             // [.hits[] | select(.title | ascii_downcase | startswith($n | ascii_downcase))][0]).project_id // empty')
  fi
  echo "$pid"
}

download_project() {
  local id="$1" label="${2:-$1}" info side ver url dep
  if grep -qx "$id" <<<"$INSTALLED"; then echo "   = ${label}: already installed"; return 0; fi
  INSTALLED="$INSTALLED"$'\n'"$id"

  info=$(mr "$API/project/$id" 2>/dev/null) || { echo "   ! ${label}: could not query Modrinth"; return 1; }
  label=$(jq -r '.title' <<<"$info")
  side=$(jq -r '.server_side' <<<"$info")
  if [ "$side" = "unsupported" ]; then echo "   - ${label}: client-only, does not belong on the server (skipped)"; return 0; fi

  ver=$(mr -G "$API/project/$id/version" \
        --data-urlencode "game_versions=[\"${MC_VERSION}\"]" \
        --data-urlencode 'loaders=["fabric"]' 2>/dev/null \
        | jq 'map(select(.version_type=="release"))[0] // .[0]')
  if [ -z "$ver" ] || [ "$ver" = "null" ]; then
    echo "   ! ${label}: no version for Fabric ${MC_VERSION} (skipped)"; return 1
  fi
  url=$(jq -r '.files | (map(select(.primary))[0] // .[0]) | .url' <<<"$ver")
  echo "   + ${label}: ${url##*/}"
  wget -q -P "$MODS_DIR" "$url" || { echo "   ! download failed: $url"; return 1; }

  for dep in $(jq -r '.dependencies[] | select(.dependency_type=="required") | .project_id // empty' <<<"$ver"); do
    download_project "$dep"
  done
}

install_item() {
  local item="$1" pid
  case "$item" in
    http://*|https://*)
      echo "   + URL: ${item##*/}"; wget -q -P "$MODS_DIR" "$item" || echo "   ! download failed" ;;
    *.jar)
      if [ ! -f "$item" ]; then
        echo "   ! $item does not exist"
      elif cp "$item" "$MODS_DIR/"; then
        echo "   + local jar: $(basename "$item")"
      else
        echo "   ! could not copy $item"
      fi ;;
    *)
      pid=$(resolve_project "$item")
      if [ -n "$pid" ]; then
        download_project "$pid" "$item"
      else
        echo "   ! '$item' not found on Modrinth for Fabric (if it is from CurseForge, download it and pass it as a .jar)"
      fi ;;
  esac
}

cmd_add() {
  [ "$#" -gt 0 ] || die "Usage: $0 add <mod> [<mod> ...]"
  mkdir -p "$MODS_DIR"
  stop_server
  # backups.sh sees the server already stopped, so it does not restart it
  bash "$BACKUP_SCRIPT" create || { start_server; die "Backup failed; nothing was installed"; }
  scan_installed
  local before after m
  before=$(ls -1 "$MODS_DIR")
  echo ">> Installing mods"
  for m in "$@"; do install_item "$m"; done
  chown -R minecraft:minecraft "$SERVER_DIR"
  after=$(ls -1 "$MODS_DIR")
  echo
  echo ">> New jars (players need these too in their launcher if the mod is client+server):"
  comm -13 <(echo "$before") <(echo "$after") | sed 's/^/     /'
  echo
  start_server
}

# ---------------------------- utilities ----------------------------
cmd_list() {
  echo ">> Mods in $MODS_DIR"
  ls -1S "$MODS_DIR"/*.jar 2>/dev/null | while read -r f; do printf '   %6s  %s\n' "$(du -h "$f" | cut -f1)" "$(basename "$f")"; done
  echo; echo ">> Memory (heap of the running server: $(ps -eo args | grep -o -- '-Xmx[0-9A-Za-z]*' | head -1 || true))"
  free -m | awk 'NR<=2'
}

cmd_clientpack() {
  command -v zip >/dev/null || dnf install -y zip >/dev/null
  local out
  out="/opt/minecraft/client-mods_$(date +%Y%m%d).zip"
  rm -f "$out"; zip -qj "$out" "$MODS_DIR"/*.jar || die "No mods to pack in $MODS_DIR"
  chmod 644 "$out"
  echo ">> $out ($(du -h "$out" | cut -f1))"
  echo "   Download it to your PC:  scp -i YOUR_KEY.pem ec2-user@SERVER_IP:$out ."
  echo "   Players: delete the mods folder of their instance and unzip this file there."
}

case "${1:-}" in
  add)        shift; cmd_add "$@" ;;
  list)       cmd_list ;;
  clientpack) cmd_clientpack ;;
  *)          sed -n '2,18p' "$0" ;;
esac
