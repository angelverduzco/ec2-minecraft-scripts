#!/bin/bash
# Mod manager for a Fabric server already installed in /opt/minecraft/server
# (run install-fabric.sh first). Requires backups.sh in the same folder; it runs
# automatically before installing anything.
#
# Usage (always with sudo):
#   sudo ./mods.sh add <mod> [<mod> ...]    # backup + install mods + restart
#   sudo ./mods.sh remove [--force] [--orphans] <mod> [<mod> ...]   # backup + remove mods + restart
#   sudo ./mods.sh list                     # installed mods, sizes and RAM
#   sudo ./mods.sh clientpack               # zip with the mods for the players
# Backups/restore: sudo ./backups.sh create|list|restore
#
# <mod> (add) can be:
#   - a Modrinth slug          ->  chatimage
#   - a name (searched)        ->  "Sophisticated Backpacks"
#   - a local .jar             ->  /home/ec2-user/ftb-teams-fabric-2101.1.10.jar
#   - a direct URL to a .jar   ->  https://.../mod.jar
# Required Modrinth dependencies are downloaded automatically.
# Client-only mods are skipped (they must not go on the server).
#
# <mod> (remove) is the name, slug or .jar file name of an installed mod.
# A mod that another installed mod still requires is skipped unless --force is given.
# Dependencies nobody needs anymore are offered for removal (--orphans removes them without asking).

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
FABRIC_API_ID="P7dR8mSH"   # Modrinth id of Fabric API: never offered for removal as an orphan
WAS_RUNNING=0
# Filled by inventory() for the remove command
declare -A JAR_PROJECT=()    # jar file name -> Modrinth project id
declare -A PROJECT_DEPS=()   # project id -> space separated ids of its required dependencies
declare -A PROJECT_SLUG=()   # project id -> slug
declare -A PROJECT_TITLE=()  # project id -> title
declare -A TARGET_PROJ=()    # project ids selected for removal
RESOLVED=()                  # jars matched by resolve_installed()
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

# ---------------------------- remove ----------------------------
# Read-only: asks Modrinth (by file hash) which project and required dependencies each installed jar has.
# Jars Modrinth does not know (local jars) stay out of the maps and can only be matched by file name.
inventory() {
  local -A sha_jar=()
  local -a jars=()
  local f sum hashes resp ids presp h pid deps slug title
  for f in "$MODS_DIR"/*.jar; do [ -f "$f" ] && jars+=("$f"); done
  [ "${#jars[@]}" -gt 0 ] || return 0

  while read -r sum f; do sha_jar[$sum]=$(basename "$f"); done < <(sha1sum "${jars[@]}")
  hashes=$(printf '%s\n' "${!sha_jar[@]}" | jq -R . | jq -sc .)
  resp=$(mr -H 'Content-Type: application/json' \
         -d "{\"hashes\":$hashes,\"algorithm\":\"sha1\"}" "$API/version_files") || return 1
  while IFS=$'\t' read -r h pid deps; do
    [ -n "$h" ] && [ -n "${sha_jar[$h]:-}" ] || continue
    JAR_PROJECT[${sha_jar[$h]}]=$pid
    PROJECT_DEPS[$pid]="$deps"
  done < <(jq -r 'to_entries[] | [.key, .value.project_id,
                 ([.value.dependencies[] | select(.dependency_type=="required") | .project_id // empty] | join(" "))] | @tsv' <<<"$resp")

  [ "${#PROJECT_DEPS[@]}" -gt 0 ] || return 0
  ids=$(printf '%s\n' "${!PROJECT_DEPS[@]}" | jq -R . | jq -sc .)
  presp=$(mr -G "$API/projects" --data-urlencode "ids=$ids") || return 1
  while IFS=$'\t' read -r pid slug title; do
    PROJECT_SLUG[$pid]=$slug
    PROJECT_TITLE[$pid]=$title
  done < <(jq -r '.[] | [.id, .slug, .title] | @tsv' <<<"$presp")
}

label_of() { echo "${PROJECT_TITLE[$1]:-$1}"; }

# True if installed project $1 requires project $2
requires() { [[ " ${PROJECT_DEPS[$1]:-} " == *" $2 "* ]]; }

# Fills RESOLVED with the installed jars matching $1: exact jar name, then slug/title of an
# installed project, then a unique part of a jar name. Returns 1 if none, 2 if ambiguous.
resolve_installed() {
  local q="$1" ql base jar pid b f t
  local -a hits=()
  RESOLVED=()
  ql="${q,,}"
  base="${q##*/}"
  if [[ "$base" == *.jar ]] && [ -f "$MODS_DIR/$base" ]; then RESOLVED=("$base"); return 0; fi

  for jar in "${!JAR_PROJECT[@]}"; do
    pid="${JAR_PROJECT[$jar]}"
    t="${PROJECT_TITLE[$pid]:-}"
    if [ "${PROJECT_SLUG[$pid]:-}" = "$ql" ] || [ "${t,,}" = "$ql" ]; then hits+=("$jar"); fi
  done
  if [ "${#hits[@]}" -eq 0 ]; then
    for f in "$MODS_DIR"/*.jar; do
      [ -f "$f" ] || continue
      b=$(basename "$f")
      if [[ "${b,,}" == *"$ql"* ]]; then hits+=("$b"); fi
    done
    if [ "${#hits[@]}" -gt 1 ]; then
      echo "   ? $q: matches several jars, be more specific or use the full .jar name:"
      printf '       %s\n' "${hits[@]}"
      return 2
    fi
  fi
  [ "${#hits[@]}" -gt 0 ] || return 1
  RESOLVED=("${hits[@]}")
}

# Prints the titles of installed projects that are NOT being removed and require project $1
dependents_of() {
  local p out=""
  for p in "${!PROJECT_DEPS[@]}"; do
    [ -z "${TARGET_PROJ[$p]:-}" ] || continue
    if requires "$p" "$1"; then out="${out:+$out, }$(label_of "$p")"; fi
  done
  echo "$out"
}

cmd_remove() {
  local force=0 orphans=0 a j t p d rc needed ans f
  local -a args=() jars=() to_delete=() orphan_jars=()
  local -A removed=() orphan=() blocked=() forced=()

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --force)   force=1 ;;
      --orphans) orphans=1 ;;
      --)        shift; args+=("$@"); break ;;
      -*)        die "Unknown option: $1" ;;
      *)         args+=("$1") ;;
    esac
    shift
  done
  [ "${#args[@]}" -gt 0 ] || die "Usage: $0 remove [--force] [--orphans] <mod> [<mod> ...]"
  [ -d "$MODS_DIR" ] || die "$MODS_DIR does not exist"

  echo ">> Checking installed mods"
  if ! inventory; then
    [ "$force" -eq 1 ] || die "Could not query Modrinth, so the mods that depend on the ones you remove cannot be checked. Retry later or use --force."
    echo "!! Modrinth is unreachable: matching by .jar name only, no dependency checks"
  fi

  # 1) Match the arguments against what is installed
  for a in "${args[@]}"; do
    resolve_installed "$a"; rc=$?
    if [ "$rc" -eq 1 ]; then echo "   ? $a: not installed"; continue; fi
    [ "$rc" -eq 0 ] || continue
    for j in "${RESOLVED[@]}"; do
      jars+=("$j")
      if [ -n "${JAR_PROJECT[$j]:-}" ]; then TARGET_PROJ[${JAR_PROJECT[$j]}]=1; fi
    done
  done

  # 2) Mods that a remaining mod still requires cannot go (repeat: skipping one can pin another)
  local changed=1 dep_list
  while [ "$changed" -eq 1 ]; do
    changed=0
    for t in "${!TARGET_PROJ[@]}"; do
      dep_list=$(dependents_of "$t")
      [ -n "$dep_list" ] || continue
      if [ "$force" -eq 1 ]; then
        forced[$t]="$dep_list"
      else
        blocked[$t]="$dep_list"
        unset "TARGET_PROJ[$t]"
        changed=1
      fi
    done
  done

  for j in "${jars[@]}"; do
    p="${JAR_PROJECT[$j]:-}"
    if [ -z "$p" ] || [ -n "${TARGET_PROJ[$p]:-}" ]; then
      to_delete+=("$j")
    fi
  done
  for t in "${!blocked[@]}"; do
    echo "   ! $(label_of "$t"): skipped, still required by ${blocked[$t]} (use --force to remove it anyway)"
  done
  for t in "${!forced[@]}"; do
    echo "   ! $(label_of "$t"): removed anyway, ${forced[$t]} still requires it and may fail to start"
  done

  # 3) Dependencies of the removed mods that no remaining mod needs (Fabric API is never offered)
  for t in "${!TARGET_PROJ[@]}"; do removed[$t]=1; done
  changed=1
  while [ "$changed" -eq 1 ]; do
    changed=0
    for t in "${!removed[@]}"; do
      for d in ${PROJECT_DEPS[$t]:-}; do
        [ -n "${PROJECT_DEPS[$d]+x}" ] || continue      # not installed
        [ "$d" != "$FABRIC_API_ID" ] || continue
        [ -z "${removed[$d]:-}" ] || continue
        needed=0
        for p in "${!PROJECT_DEPS[@]}"; do
          [ -z "${removed[$p]:-}" ] || continue
          if requires "$p" "$d"; then needed=1; break; fi
        done
        if [ "$needed" -eq 0 ]; then removed[$d]=1; orphan[$d]=1; changed=1; fi
      done
    done
  done

  if [ "${#orphan[@]}" -gt 0 ]; then
    echo ">> Dependencies no other installed mod needs anymore:"
    for d in "${!orphan[@]}"; do echo "     $(label_of "$d")"; done
    ans="n"
    if [ "$orphans" -eq 1 ]; then
      ans="y"
    elif [ -t 0 ]; then
      read -r -p "   Remove them too? [y/N] " ans
    else
      echo "   (not removed; run again with --orphans to remove them)"
    fi
    if [[ "$ans" =~ ^[Yy]$ ]]; then
      for j in "${!JAR_PROJECT[@]}"; do
        if [ -n "${orphan[${JAR_PROJECT[$j]}]:-}" ]; then orphan_jars+=("$j"); fi
      done
      to_delete+=("${orphan_jars[@]}")
    fi
  fi

  if [ "${#to_delete[@]}" -eq 0 ]; then
    echo ">> Nothing to remove; the server was not touched."
    return 0
  fi

  # 4) Backup, delete, restart
  echo ">> Jars to remove:"
  printf '     %s\n' "${to_delete[@]}"
  stop_server
  # backups.sh sees the server already stopped, so it does not restart it
  bash "$BACKUP_SCRIPT" create || { start_server; die "Backup failed; nothing was removed"; }
  for j in "${to_delete[@]}"; do
    f="$MODS_DIR/$(basename -- "$j")"       # only files inside mods/, never a user-given path
    if [ -f "$f" ] && [[ "$f" == *.jar ]]; then
      rm -f -- "$f" && echo "   - $j"
    fi
  done
  echo
  echo ">> Settings in $SERVER_DIR/config are kept. A removed mod that added blocks, items or terrain"
  echo "   can leave gaps in the existing world; restore the backup above if something looks wrong."
  echo "   Players must remove these jars from their launcher too (run clientpack for a fresh zip)."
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
  remove)     shift; cmd_remove "$@" ;;
  list)       cmd_list ;;
  clientpack) cmd_clientpack ;;
  *)          sed -n '2,23p' "$0" ;;
esac
