#!/bin/bash
# Converts an already installed vanilla server (/opt/minecraft/server) to Fabric.
# Installs Fabric API (required by almost every Fabric mod) through mods.sh, which
# takes a backup first. Add any other mod afterwards with: sudo ./mods.sh add <mod>
# Usage:  sudo ./install-fabric.sh
# Requires mods.sh and backups.sh in the same folder.

# ============================ CONFIGURATION ============================
MC_VERSION="${MC_VERSION:-1.21.1}"   # Must match your current world's version
# =======================================================================

set -euo pipefail
export MC_VERSION
SERVER_DIR=/opt/minecraft/server
MODS_DIR=$SERVER_DIR/mods
SERVICE=minecraft
MODS_SCRIPT="$(dirname "$(readlink -f "$0")")/mods.sh"
FABRIC_META=https://meta.fabricmc.net/v2/versions

die() { echo "ERROR: $*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "Run with sudo: sudo $0"
[ -f "$SERVER_DIR/server.jar" ] || die "$SERVER_DIR/server.jar does not exist; run install-server.sh first"
[ -f "$MODS_SCRIPT" ] || die "Missing $MODS_SCRIPT (keep it next to this script)"

# Install only what is missing. Amazon Linux 2023 ships curl-minimal, and asking dnf for "curl"
# conflicts with it.
for c in curl jq wget; do
  command -v "$c" >/dev/null || dnf install -y "$c" >/dev/null
done

WAS_RUNNING=0
if systemctl is-active --quiet "$SERVICE"; then WAS_RUNNING=1; fi

restart_if_needed() {
  if [ "$WAS_RUNNING" -eq 1 ]; then
    echo ">> Starting the server"
    systemctl start "$SERVICE"
  fi
}

echo ">> Stopping the server"
systemctl stop "$SERVICE"

cd "$SERVER_DIR"

# Backup + Fabric API. mods.sh sees the server stopped, so it does not restart it.
# This runs before the jar is touched, so the backup holds the untouched vanilla server.
echo ">> Installing Fabric API (backup first)"
if ! bash "$MODS_SCRIPT" add fabric-api || ! compgen -G "$MODS_DIR/fabric-api-*.jar" >/dev/null; then
  restart_if_needed
  die "Fabric API was not installed; the vanilla server was left unchanged"
fi

# Download the Fabric server jar to a temp file so a failure never leaves a broken server.jar
echo ">> Downloading the Fabric server for Minecraft ${MC_VERSION}"
LOADER_VERSION=$(curl -fsS "$FABRIC_META/loader" | jq -r 'map(select(.stable))[0].version')
INSTALLER_VERSION=$(curl -fsS "$FABRIC_META/installer" | jq -r 'map(select(.stable))[0].version')
if [ -z "$LOADER_VERSION" ] || [ "$LOADER_VERSION" = "null" ] || [ -z "$INSTALLER_VERSION" ] || [ "$INSTALLER_VERSION" = "null" ]; then
  restart_if_needed
  die "Could not get the Fabric loader/installer versions; the vanilla jar was left in place"
fi
if ! wget -q -O server.fabric.jar.tmp "$FABRIC_META/loader/${MC_VERSION}/${LOADER_VERSION}/${INSTALLER_VERSION}/server/jar"; then
  rm -f server.fabric.jar.tmp
  restart_if_needed
  die "Fabric download failed; the vanilla jar was left in place"
fi

# Keep the original vanilla jar (never overwrite it if this script is re-run)
[ -f server.vanilla.jar.bak ] || mv server.jar server.vanilla.jar.bak
mv -f server.fabric.jar.tmp server.jar

chown -R minecraft:minecraft /opt/minecraft/

echo ">> Starting the server"
systemctl start "$SERVICE"
echo "Done. Check the startup with: sudo journalctl -u $SERVICE -f"
echo "Add mods with: sudo $(dirname "$MODS_SCRIPT")/mods.sh add <mod>"
