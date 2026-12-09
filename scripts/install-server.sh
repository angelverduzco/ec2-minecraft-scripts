#!/bin/bash

# *** INSERT SERVER DOWNLOAD URL BELOW ***
# Do not add any spaces between your link and the "=", otherwise it won't work. EG: MINECRAFTSERVERURL=https://urlexample

MINECRAFTSERVERURL=https://piston-data.mojang.com/v1/objects/59353fb40c36d304f2035d51e7d6e6baa98dc05c/server.jar

# Download Java 21 and wget
sudo yum install -y java-21-amazon-corretto-headless wget

# Install MC Java server in a directory we create
adduser minecraft
mkdir -p /opt/minecraft/server/
cd /opt/minecraft/server

# Download server jar file from Minecraft official website
wget $MINECRAFTSERVERURL

# Generate Minecraft server files and create scripts
# First run only generates eula.txt and the server files, so a small fixed heap is enough
java -Xmx1G -Xms1G -jar server.jar nogui
sleep 40
sed -i 's/false/true/p' eula.txt

# The heap size is calculated every time the server starts, so it adapts if the instance type changes.
# Override it with MC_RAM (e.g. MC_RAM=5G) in memory.conf or in the environment.
cat > memory.conf <<'EOF'
# Uncomment to set the Minecraft heap size manually instead of auto-detecting it.
# Examples: 2G, 5G, 6144M
#MC_RAM=4G
EOF
cat > start <<'EOF'
#!/bin/bash
set -eu

SERVER_DIR=/opt/minecraft/server
OS_HEADROOM_MB=1024   # RAM left for the OS and the JVM's non-heap memory
MIN_TOTAL_MB=1800     # Below this the server is not viable
MAX_HEAP_MB=12288     # Larger heaps need GC tuning

# Precedence: MC_RAM environment variable > memory.conf > automatic detection
ENV_RAM="${MC_RAM:-}"
if [ -f "$SERVER_DIR/memory.conf" ]; then
  # shellcheck disable=SC1091
  . "$SERVER_DIR/memory.conf"
fi
MC_RAM="${ENV_RAM:-${MC_RAM:-}}"

if [ -z "$MC_RAM" ]; then
  total_mb=$(awk '/^MemTotal:/ {print int($2 / 1024)}' /proc/meminfo)
  if [ "$total_mb" -lt "$MIN_TOTAL_MB" ]; then
    echo ">> ERROR: only ${total_mb} MB of RAM detected, at least ${MIN_TOTAL_MB} MB is required. Use a larger instance." >&2
    exit 1
  fi
  heap_mb=$((total_mb - OS_HEADROOM_MB))
  if [ "$heap_mb" -gt "$MAX_HEAP_MB" ]; then heap_mb=$MAX_HEAP_MB; fi
  MC_RAM="${heap_mb}M"
fi

if ! [[ "$MC_RAM" =~ ^[0-9]+[MG]$ ]]; then
  echo ">> ERROR: invalid MC_RAM value '$MC_RAM' (expected e.g. 4G or 4096M)" >&2
  exit 1
fi

echo ">> Starting Minecraft with a ${MC_RAM} heap"
cd "$SERVER_DIR"
exec java -Xmx"$MC_RAM" -Xms"$MC_RAM" -jar server.jar nogui
EOF
chmod +x start
sleep 1
touch stop
printf '#!/bin/bash\nkill -9 $(ps -ef | pgrep -f "java")' >> stop
chmod +x stop
sleep 1

# Ensure the minecraft user owns all generated server files
chown -R minecraft:minecraft /opt/minecraft/

# Create SystemD Script to run Minecraft server jar on reboot
cd /etc/systemd/system/
touch minecraft.service
printf '[Unit]\nDescription=Minecraft Server on start up\nWants=network-online.target\n[Service]\nUser=minecraft\nWorkingDirectory=/opt/minecraft/server\nExecStart=/opt/minecraft/server/start\nStandardInput=null\n[Install]\nWantedBy=multi-user.target' >> minecraft.service
sudo systemctl daemon-reload
sudo systemctl enable minecraft.service
sudo systemctl start minecraft.service

# End script