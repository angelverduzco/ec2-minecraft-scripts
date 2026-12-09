# EC2 Minecraft Scripts

A collection of scripts to install, maintain, and monitor a Minecraft Java server hosted on an AWS EC2 instance running **Amazon Linux 2023**.

## Scripts

| Script | Purpose | Run as |
| --- | --- | --- |
| [`scripts/install-server.sh`](#install-the-server) | Installs Java 21 and a vanilla Minecraft server as a `systemd` service | `sudo` |
| [`scripts/reset-world.sh`](#reset-the-world) | Backs up and regenerates the world, optionally with a given seed | `sudo` |
| [`scripts/backups.sh`](#backups) | Creates, lists, and restores backups of the whole server directory, with optional S3 copy | `sudo` |
| [`scripts/install-fabric.sh`](#install-fabric) | One-time conversion of the vanilla server to Fabric (installs Fabric API) | `sudo` |
| [`scripts/mods.sh`](#add-and-manage-mods) | Day-to-day mod manager: adds and removes mods (with backup), lists them, and builds a client mod pack | `sudo` |
| [`scripts/auto-shutdown.sh`](#auto-shutdown-when-the-server-is-idle) | Stops the server and powers off the instance after 30 minutes without players | `root` (cron) |
| [`scripts/server-stats.js`](#sync-player-stats-to-s3) | Uploads player statistics to an S3 bucket as `stats.json` | `ec2-user` (cron) |
| [`scripts/server-status.js`](#sync-server-status-to-s3) | Queries the Minecraft server directly over TCP and uploads its live status and online players to S3 | `ec2-user` (cron) |

## Requirements

- An Amazon Linux 2023 EC2 instance with `sudo` access. The server heap is calculated on every start as the total RAM minus 1 GB (capped at 12 GB), so it adapts if you change the instance type. At least 2 GB of RAM is required and 4 GB or more is recommended. To set it manually, uncomment `MC_RAM` (e.g. `MC_RAM=5G`) in `/opt/minecraft/server/memory.conf` and run `sudo systemctl restart minecraft`.
- A security group rule that allows inbound TCP traffic on port `25565`.
- Git, to clone this repository.
- For the stats sync and server status scripts: Node.js, an S3 bucket, and an IAM role attached to the instance.

## Getting started

Clone the repository on the instance:

```bash
sudo dnf install -y git
cd /home/ec2-user
git clone https://github.com/angelverduzco/ec2-minecraft-scripts.git
cd ec2-minecraft-scripts
```

The shell scripts are executable, so run them directly (for example `sudo ./scripts/reset-world.sh`) instead of using `sudo bash <script>`. If a script is not executable after cloning, run `chmod +x scripts/*.sh`.

Server layout used by the shell scripts:

| Item | Value |
| --- | --- |
| Server directory | `/opt/minecraft/server` |
| Backups directory | `/opt/minecraft/backups` |
| System user | `minecraft` |
| Service | `minecraft.service` |

## Install the server

`scripts/install-server.sh` installs Amazon Corretto 21, creates the `minecraft` user, downloads the server jar, accepts the EULA, and registers and starts the `minecraft` service so it also starts on boot.

1. Open `scripts/install-server.sh` and set `MINECRAFTSERVERURL` to the server jar URL for the version you want (from the [official Minecraft download page](https://www.minecraft.net/en-us/download/server)). Do not add spaces around the `=`.
2. Run it:

   ```bash
   sudo ./scripts/install-server.sh
   ```

   The script waits about 40 seconds while the server generates its files, so it takes a minute to finish.

By running it you accept the [Minecraft EULA](https://aka.ms/MinecraftEULA).

Useful commands once the server is installed:

```bash
sudo systemctl status minecraft      # service status
sudo systemctl restart minecraft     # restart the server
sudo journalctl -u minecraft -f      # follow the server log
```

## Reset the world

`scripts/reset-world.sh` stops the server, saves a compressed backup of the current world to `/opt/minecraft/backups`, deletes it, sets the seed in `server.properties`, and starts the server again so it generates a new world.

```bash
sudo ./scripts/reset-world.sh                          # new world with a random seed
sudo ./scripts/reset-world.sh 123456789                # new world with a specific seed
sudo ./scripts/reset-world.sh "-4172144997902289642"   # quote negative seeds
sudo ./scripts/reset-world.sh --same-seed              # new world reusing the current seed (alias: -s)
```

| Option | Description |
| --- | --- |
| *(none)* | Generates the new world with a random seed. |
| `SEED` | Uses the given seed. Quote negative seeds. |
| `-s`, `--same-seed` | Regenerates the world reusing the current world's seed. Cannot be combined with `SEED`. |
| `-h`, `--help` | Prints the usage message and exits. |

The seed may only contain letters, digits, spaces, hyphens, and underscores; any other character is removed. The backup is named `<level-name>_<YYYYMMDD_HHMMSS>.tar.gz`.

### Reuse the current seed

Use `--same-seed` to get a fresh world (new chunks, no player-made changes) with the same terrain as the current one:

```bash
sudo ./scripts/reset-world.sh --same-seed
```

The script finds the current seed before stopping the server:

1. It reads `level-seed=` from `server.properties`.
2. If that value is empty (the world was created with a random seed), it reads the seed from `<level-name>/level.dat` using `python3`.

It then prints `>> Reusing current seed: <seed>`, backs up and deletes the world, writes the seed to `server.properties`, and restarts the server. If the seed cannot be determined, the script exits with an error **without stopping the server or touching the world**. In that case, run `/seed` in game and pass it explicitly:

```bash
sudo ./scripts/reset-world.sh "<seed>"
```

After the server starts, run `/seed` in game to confirm it matches the previous one. Note that the seed stays set in `server.properties`, so later resets without arguments will overwrite it with an empty value (random seed).

### Effect on player stats

The reset deletes `world/stats`, which is where the stats sync reads from. On its next run, the sync overwrites `stats.json` in S3 with the players of the new world only, so the previous history disappears from anything that reads that file. The backup in `/opt/minecraft/backups` still contains the old stats files, so copy `stats.json` from the bucket first if you want to keep it.

## Backups

`scripts/backups.sh` backs up the whole server directory (`/opt/minecraft/server`: world, mods, configs) to `/opt/minecraft/backups/server_<YYYYMMDD_HHMMSS>.tar.gz`. The `logs` and `crash-reports` folders are excluded. These backups are separate from the world-only backups made by `reset-world.sh`.

```bash
sudo ./scripts/backups.sh create              # create a backup
sudo ./scripts/backups.sh list                # list backups and free disk space
sudo ./scripts/backups.sh restore <file>      # roll back to a backup
```

How it works:

- **`create`** stops the server with `systemctl stop` (so the world is saved cleanly), checks that free disk space is at least twice the server size, creates the archive, verifies it with `tar tzf`, deletes all but the newest `KEEP_BACKUPS` (default 5), and starts the server again. It only restarts the server if it was running beforehand, and waits up to `BOOT_TIMEOUT` seconds for the `Done` line in the log.
- **`restore`** verifies the archive, stops the server, moves the current directory to `/opt/minecraft/server.broken_<timestamp>`, extracts the backup, fixes ownership, and starts the server. If extraction fails, the previous state is put back. Delete the `.broken_*` directory once you have confirmed the restored server works.

Backup files are readable by root only, because they can include `server.properties` secrets such as the RCON password.

### Copy backups to S3 (optional)

The bucket name is not stored in the repository. Pass it as an environment variable; if it is not set, backups stay local only:

```bash
sudo S3_BUCKET=your-bucket-name ./scripts/backups.sh create
```

Each backup is uploaded to `s3://your-bucket-name/minecraft/`. The bucket can be created before the instance exists, but the instance role needs permission to write to it. The role used for the stats sync only allows `stats.json`, so add:

```json
{
  "Effect": "Allow",
  "Action": "s3:PutObject",
  "Resource": "arn:aws:s3:::YOUR_BUCKET_NAME/minecraft/*"
}
```

If the upload fails (for example `AccessDenied`), the script prints a warning and keeps the local backup. S3 copies are not rotated; delete old ones manually or with a bucket lifecycle rule.

To run a daily backup from root's cron (`sudo crontab -e`):

```cron
0 5 * * * S3_BUCKET=your-bucket-name /home/ec2-user/ec2-minecraft-scripts/scripts/backups.sh create >> /var/log/mc-backup.log 2>&1
```

The server is offline while the backup runs. Avoid scheduling it close to the auto-shutdown check, and note that it will not start a server that was already stopped.

## Install Fabric

`scripts/install-fabric.sh` converts an already installed vanilla server to [Fabric](https://fabricmc.net/). The Fabric jar replaces `server.jar`, so the `start` script and the `systemd` service do not change. The original jar is kept as `server.vanilla.jar.bak`. It also installs [Fabric API](https://modrinth.com/mod/fabric-api), which almost every Fabric mod requires, through [`mods.sh`](#add-and-manage-mods); that takes a backup first, so the backup holds the untouched vanilla server. If anything fails before the jar is replaced, the vanilla server is left as it was. It needs `mods.sh` and `backups.sh` in the same folder.

The Minecraft version is set by `MC_VERSION` at the top of the script (default `1.21.1`) and must match your current world. You can also pass it as an environment variable, and it is forwarded to `mods.sh`:

```bash
sudo MC_VERSION=1.21.1 ./scripts/install-fabric.sh
```

Clients need the same mods and the Fabric loader to join a modded server. Run the script once, then add mods with [`mods.sh`](#add-and-manage-mods). To change the seed or wipe the world (for example for terrain mods), use [`reset-world.sh`](#reset-the-world).

## Add and manage mods

`scripts/mods.sh` adds and manages mods on a server that already runs Fabric (run [`install-fabric.sh`](#install-fabric) first). It needs `backups.sh` in the same folder. The Minecraft version is set by `MC_VERSION` at the top of the script (or the `MC_VERSION` environment variable); keep it equal to the one used with `install-fabric.sh`.

```bash
sudo ./scripts/mods.sh add <mod> [<mod> ...]    # backup + install mods + restart
sudo ./scripts/mods.sh remove [--force] [--orphans] <mod> [<mod> ...]   # backup + remove mods + restart
sudo ./scripts/mods.sh list                     # installed mods, sizes, and memory
sudo ./scripts/mods.sh clientpack               # zip of the mods for the players
```

### Add a mod, step by step

1. Find the mod on [Modrinth](https://modrinth.com/mods) and check that it supports **Fabric** and your `MC_VERSION`. The slug is the last part of its URL (`modrinth.com/mod/waystones` -> `waystones`).
2. Warn your players: the server restarts and is offline for a few minutes (backup, download, boot).
3. Run `add` with the slug or the name:

   ```bash
   cd /home/ec2-user/ec2-minecraft-scripts
   sudo ./scripts/mods.sh add waystones                 # one mod by slug
   sudo ./scripts/mods.sh add "Just Enough Items"       # by name (quote names with spaces)
   sudo ./scripts/mods.sh add waystones chatimage       # several at once
   ```

4. Read the output. `+` means installed, `=` already installed, `-` client-only (skipped), and `!` an error such as a mod with no Fabric build for your version. The script ends with the list of new jars and waits for the server to log `Done`.
5. Make sure the server is healthy: `sudo journalctl -u minecraft -n 50 --no-pager`. If it crashed, roll back (see below).
6. If the mod must also be installed on the client (most content mods are), generate the pack for your players:

   ```bash
   sudo ./scripts/mods.sh clientpack
   ```

### Remove a mod

```bash
sudo ./scripts/mods.sh remove waystones                  # by slug
sudo ./scripts/mods.sh remove "Just Enough Items"        # by name (quote names with spaces)
sudo ./scripts/mods.sh remove waystones-fabric-1.21.1-21.1.48.jar   # by jar name (see `mods.sh list`)
```

`<mod>` is matched against what is installed (name, slug, or `.jar` name), never searched on Modrinth. A part of a jar name works too if it matches a single jar. How `remove` works:

1. Identifies the installed mods and their required dependencies by file hash (read-only; the server keeps running). If nothing matches, it exits without touching the server.
2. A mod that another installed mod still requires is **skipped** and reported. Pass `--force` to remove it anyway (the dependent mod may then fail to start).
3. Lists the dependencies that nothing needs anymore once the mods are gone (for example a library only the removed mod used). It asks whether to remove them too; pass `--orphans` to remove them without asking. Without a terminal it only lists them. Fabric API is never offered.
4. Stops the server, creates a full backup with [`backups.sh create`](#backups) (if it fails, nothing is removed), deletes only the jars inside `mods/`, and starts the server again.

Notes:

- Mod settings in `config/` are kept, so re-adding the mod later restores them.
- Removing a mod that added blocks, items, or terrain (for example a worldgen mod) can leave gaps in the existing world. Roll back with `sudo ./scripts/backups.sh restore <file>` if something looks wrong.
- Players must remove the same jars from their launcher. Run `clientpack` again for a fresh zip.
- Jars Modrinth does not know (local jars) can be removed by name, but their dependencies cannot be checked.

#### Mods that are not on Modrinth

Download the `.jar` (for example from CurseForge) and pass it by path or URL:

```bash
scp -i YOUR_KEY.pem my-mod.jar ec2-user@SERVER_IP:/home/ec2-user/      # from your PC
sudo ./scripts/mods.sh add /home/ec2-user/my-mod.jar                    # local jar
sudo ./scripts/mods.sh add https://example.com/my-mod.jar               # or a direct URL
```

Jars added this way are not scanned for dependencies; install any required ones yourself. Only use sources you trust.

#### Reference

`<mod>` can be:

| Form | Example |
| --- | --- |
| Modrinth slug | `chatimage` |
| Name (searched on Modrinth) | `"Sophisticated Backpacks"` |
| Local `.jar` | `/home/ec2-user/my-mod.jar` |
| Direct URL to a `.jar` | `https://example.com/mod.jar` |

How `add` works:

1. Stops the server and creates a full backup with [`backups.sh create`](#backups). If the backup fails, nothing is installed and the server is started again.
2. Detects which mods are already installed (by file hash) to avoid duplicate jars.
3. Downloads each mod and its required dependencies from Modrinth. Client-only mods are skipped, and mods without a Fabric build for `MC_VERSION` are reported and skipped.
4. Fixes ownership, prints the new jars, and starts the server (waiting up to `BOOT_TIMEOUT` seconds for the `Done` line in the log).

If the server fails to start after a change, roll back with `sudo ./scripts/backups.sh list` and `sudo ./scripts/backups.sh restore <file>`.

`clientpack` writes `/opt/minecraft/client-mods_<YYYYMMDD>.zip` with every jar in `mods/`. Download it with `scp`, and have players replace the `mods` folder of their instance with its contents.

## Auto-shutdown when the server is idle

An EC2 instance is billed for compute while it is `running`, even if nobody is playing. `scripts/auto-shutdown.sh` checks every 10 minutes for established TCP connections on port `25565`. After 3 consecutive checks with no players (30 minutes), it stops `minecraft.service` gracefully so the world is saved, and then powers off the instance (`shutdown -h now`). The instance ends in the `stopped` state. Start it again from the EC2 console when you want to play.

### Requirements

- `cron`. Amazon Linux 2023 does not include it by default:

  ```bash
  sudo dnf install -y cronie
  sudo systemctl enable --now crond
  sudo systemctl status crond
  ```

- The `ss` command (from `iproute`), which is preinstalled on Amazon Linux 2023.
- Root privileges: the script runs from root's crontab because it stops a service and powers off the machine.

### Install

Copy the script to `/usr/local/bin` with root-only permissions:

```bash
cd /home/ec2-user/ec2-minecraft-scripts
sudo install -m 700 -o root -g root scripts/auto-shutdown.sh /usr/local/bin/mc-auto-shutdown.sh
```

Schedule it in root's crontab. Run `sudo crontab -e` and add this line (in `vi`, press `i` to insert, then `Esc`, `:wq`, `Enter` to save):

```cron
*/10 * * * * /usr/local/bin/mc-auto-shutdown.sh
```

Or add it without opening an editor (safe to run more than once):

```bash
(sudo crontab -l 2>/dev/null | grep -v mc-auto-shutdown; echo '*/10 * * * * /usr/local/bin/mc-auto-shutdown.sh') | sudo crontab -
```

Verify the job is registered:

```bash
sudo crontab -l
```

### Configure

The variables are at the top of the script. After editing `scripts/auto-shutdown.sh`, install it again with the `install` command above.

| Variable | Default | Purpose |
| --- | --- | --- |
| `PORT` | `25565` | Minecraft server port to monitor |
| `SERVICE_NAME` | `minecraft.service` | Service stopped before powering off |
| `COUNTER_FILE` | `/tmp/mc_idle_count` | Idle check counter (in `/tmp`, so it resets on reboot) |
| `MAX_CHECKS` | `3` | Consecutive idle checks before shutting down |
| `CHECK_INTERVAL_MIN` | `10` | Cron interval in minutes (only used in the log message) |

The idle time before shutdown is `MAX_CHECKS` × the cron interval. If you change the schedule (for example to `*/5 * * * *`), update `CHECK_INTERVAL_MIN` to match and adjust `MAX_CHECKS` to get the timeout you want.

### Test it

Before relying on the 30-minute timer, try a 2-minute version:

1. Edit the script to set `MAX_CHECKS=2` and `CHECK_INTERVAL_MIN=1`, install it again, and change the cron schedule to `* * * * *`.
2. Make sure nobody is connected, then watch the counter:

   ```bash
   watch -n 5 "cat /tmp/mc_idle_count 2>/dev/null || echo 'Waiting for the first check...'"
   ```

3. After about 2 minutes the counter reaches `2`, the server stops, your SSH session disconnects, and the instance goes from `running` to `stopped` in the EC2 console.
4. Start the instance, **connect via SSH within 2 minutes** (or the test timer shuts it down again), and restore `MAX_CHECKS=3`, `CHECK_INTERVAL_MIN=10`, and `*/10 * * * *`.

To confirm a shutdown was triggered by the script, search the system log:

```bash
sudo journalctl | grep "Minecraft Auto-Shutdown"
```

### Notes

- The public IPv4 address changes every time the instance is stopped and started, unless you attach an [Elastic IP](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/elastic-ip-addresses-eip.html).
- The idle timer starts counting as soon as the cron job runs. After starting the instance, connect before the idle checks add up to the timeout, or the instance shuts down again.
- To disable the feature temporarily, remove the line from root's crontab (`sudo crontab -e`).
- While the instance is stopped, the [stats sync](#sync-player-stats-to-s3) does not run, so `stats.json` stays as it was at the last sync. Stats from the last minutes before a shutdown (up to one sync interval) are uploaded by the first sync after the instance starts again.

## Sync player stats to S3

`scripts/server-stats.js` reads the player statistics from the server, combines them with the player names in `usercache.json`, and uploads the result to an S3 bucket as `stats.json`.

For each JSON file in `<MC_DIR>/world/stats`, it collects every stat category and metric (with the `minecraft:` prefix removed). The uploaded JSON has this shape:

```json
{
  "updatedAt": "2026-01-01T12:00:00.000Z",
  "availableStats": { "custom": ["deaths", "jump", "play_time"] },
  "players": [
    { "uuid": "00000000-0000-0000-0000-000000000000", "name": "Steve", "stats": { "custom": { "deaths": 3 } } }
  ]
}
```

Players missing from `usercache.json` are named `Unknown`.

### Install Node.js and dependencies

Install Node.js with [NVM, following AWS's instructions](https://docs.aws.amazon.com/sdk-for-javascript/v3/developer-guide/setting-up-node-on-ec2-instance.html), then install the dependencies from the repository directory:

```bash
curl -o- https://raw.githubusercontent.com/nvm-sh/nvm/v0.39.7/install.sh | bash
source ~/.bashrc
nvm install --lts
cd /home/ec2-user/ec2-minecraft-scripts
npm install --omit=dev
```

NVM installs Node.js under `/home/ec2-user/.nvm/versions/node/`. Find the exact executable with `nvm which current` (for example `/home/ec2-user/.nvm/versions/node/vXX.XX.X/bin/node`). In the commands below, replace `vXX.XX.X` with the version installed on your instance.

If `node` or `npm` fails with `error while loading shared libraries: libatomic.so.1`, install the missing library:

```bash
sudo dnf install -y libatomic
```

### Configure

The script uses these environment variables:

| Variable | Purpose |
| --- | --- |
| `MC_DIR` | Minecraft server directory containing `usercache.json` and `world/stats` (for example `/opt/minecraft/server`) |
| `S3_BUCKET` | Name of the destination S3 bucket |
| `AWS_REGION` | AWS region of the S3 bucket |

Attach an IAM role to the instance that allows `s3:PutObject` on `arn:aws:s3:::YOUR_BUCKET_NAME/stats.json`. The AWS SDK uses the instance role automatically. **Never put AWS access keys in the script, a `.env` file, or the crontab.**

Keep the settings in a `.env` file based on `.env.template`:

```bash
cd /home/ec2-user/ec2-minecraft-scripts
cp .env.template .env
nano .env
```

### Run once manually

> `vXX.XX.X` in the commands below is a placeholder. Replace it with your real version, or the command fails with `No such file or directory`. Run `nvm which current` to get the full path.

In an interactive SSH session NVM is already loaded, so the quickest test is to run it from the repository root, always passing the `.env` file:

```bash
cd /home/ec2-user/ec2-minecraft-scripts
node --env-file=.env scripts/server-stats.js
```

Without `--env-file`, the variables are not loaded and the script does not know which server directory or bucket to use.

With Node.js 20.6.0 or later, using absolute paths (the same form the cron job uses):

```bash
/home/ec2-user/.nvm/versions/node/vXX.XX.X/bin/node \
  --env-file=/home/ec2-user/ec2-minecraft-scripts/.env \
  /home/ec2-user/ec2-minecraft-scripts/scripts/server-stats.js
```

With an older version, load the variables from the shell first:

```bash
cd /home/ec2-user/ec2-minecraft-scripts
set -a; . ./.env; set +a
/home/ec2-user/.nvm/versions/node/vXX.XX.X/bin/node ./scripts/server-stats.js
```

On success, it prints `Full stats uploaded successfully.` and `stats.json` is uploaded or replaced at the root of the bucket. Errors are printed to the output and the script exits with a non-zero code.

### Run automatically with cron

Open the `ec2-user` crontab with `crontab -e` and add a line like this to sync every 15 minutes:

```cron
*/15 * * * * /home/ec2-user/.nvm/versions/node/vXX.XX.X/bin/node --env-file=/home/ec2-user/ec2-minecraft-scripts/.env /home/ec2-user/ec2-minecraft-scripts/scripts/server-stats.js >> /home/ec2-user/ec2-minecraft-scripts/sync.log 2>&1
```

For Node.js older than 20.6.0, source the `.env` file in the command instead:

```cron
*/15 * * * * set -a; . /home/ec2-user/ec2-minecraft-scripts/.env && set +a && /home/ec2-user/.nvm/versions/node/vXX.XX.X/bin/node /home/ec2-user/ec2-minecraft-scripts/scripts/server-stats.js >> /home/ec2-user/ec2-minecraft-scripts/sync.log 2>&1
```

Cron runs with a limited environment, so use absolute paths everywhere. The script runs once and exits; check `sync.log` if a scheduled run fails. On Amazon Linux 2023, make sure the cron service is running:

```bash
sudo systemctl enable --now crond
```

Common mistakes with the cron line:

- Edit the crontab of `ec2-user` (`crontab -e`, **without** `sudo`). Root's crontab (`sudo crontab -e`) is only for `auto-shutdown.sh`.
- The whole entry is a single line, with a space between the `.env` path and the `server-stats.js` path.
- Paste it inside `crontab -e`, never directly into the terminal: bash would try to run it.
- Use your real Node.js path instead of `vXX.XX.X`.

### Check the cron runs

Each run appends one line to `sync.log`. To see the latest ones, or to follow them live:

```bash
tail -n 20 /home/ec2-user/ec2-minecraft-scripts/sync.log
tail -f /home/ec2-user/ec2-minecraft-scripts/sync.log
```

A successful run looks like this, with a new line at every scheduled run:

```
[2026-01-01T12:00:01.123Z] Full stats uploaded successfully.
```

A failed run prints `Error syncing stats:` followed by the reason. If `sync.log` does not change, check whether cron launched the command:

```bash
sudo journalctl -u crond --since "10 minutes ago" | grep ec2-user
```

Confirm the upload by checking the `updatedAt` field of `stats.json` in the bucket. Responses may be cached for up to 5 minutes (`CacheControl: max-age=300`).

To test the cron job quickly, temporarily use `*/2 * * * *`, check `sync.log`, and switch back to `*/15` afterwards. `sync.log` grows with every run; empty it when needed with `: > /home/ec2-user/ec2-minecraft-scripts/sync.log`.

### Troubleshooting

| Message in `sync.log` or terminal | Likely cause |
| --- | --- |
| `No such file or directory` for the `node` path | The `vXX.XX.X` placeholder was not replaced, or the version is wrong. Check with `nvm which current`. |
| `.../.env/home/...: not found` | The space between the `.env` path and the `server-stats.js` path is missing. |
| `ENOENT ... usercache.json` | `MC_DIR` is missing or wrong in `.env` (use `/opt/minecraft/server`), or `.env` was not loaded with `--env-file`. |
| `EACCES: permission denied` | `ec2-user` cannot read the server files, which belong to `minecraft`. Check with `ls -ld /opt/minecraft/server /opt/minecraft/server/world/stats`. |
| `AccessDenied` | The instance role lacks `s3:PutObject` on `stats.json`, or `S3_BUCKET` / `AWS_REGION` are wrong. |
| `Could not load credentials` | No IAM role is attached to the instance. |

## Sync server status to S3

`scripts/server-status.js` queries the Minecraft Java server directly over TCP using the Minecraft status protocol. It does not use `node-mcstatus` or an external status API. The script uploads the live status to `data/status.json` by default in the configured S3 bucket. The JSON includes whether the server is online, the current and maximum player counts, the online player names and UUIDs, the server version, the MOTD, and an `updatedAt` timestamp. The object is overwritten on each run and cached for up to 60 seconds.

The direct TCP query has a 3-second timeout. If the server is stopped or cannot be reached at `MC_HOST` and `MC_PORT`, the script logs the connection error, reports it as offline, and still uploads a status JSON with zero players and an empty MOTD. This is separate from upload failures, which are printed as errors and cause the script to exit with a non-zero status.

For an online server, the uploaded JSON has this shape:

```json
{
  "online": true,
  "players": {
    "online": 2,
    "max": 20,
    "list": [
      {
        "name": "PlayerName",
        "uuid": "00000000-0000-0000-0000-000000000000"
      }
    ]
  },
  "version": "1.21.4",
  "motd": "Minecraft server",
  "updatedAt": "2026-12-09T17:38:55.114Z"
}
```

### Configure

The script uses the following variables from `.env`:

| Variable | Purpose |
| --- | --- |
| `MC_HOST` | Hostname or IP address of the Minecraft server. Use `127.0.0.1` if it runs on this EC2 instance. |
| `MC_PORT` | Minecraft Java server port, usually `25565`. |
| `S3_BUCKET` | Name of the destination S3 bucket. |
| `AWS_REGION` | AWS region of the S3 bucket. |
| `STATUS_KEY` | Optional S3 object key for the status JSON. Defaults to `data/status.json`. |

Set the EC2 instance's IAM role to allow `s3:PutObject` on `arn:aws:s3:::YOUR_BUCKET_NAME/data/status.json`. If `STATUS_KEY` is changed, update the IAM resource and permissions to use the configured key. Do not add AWS access keys to `.env`; the AWS SDK uses the instance role.

### Run once manually

From the repository directory, run the script with the same `.env` used for the stats sync:

```bash
cd /home/ec2-user/ec2-minecraft-scripts
node --env-file=.env scripts/server-status.js
```

For cron, use the absolute Node.js path found with `nvm which current` and the absolute paths to the `.env` file and script:

```bash
/home/ec2-user/.nvm/versions/node/vXX.XX.X/bin/node \
  --env-file=/home/ec2-user/ec2-minecraft-scripts/.env \
  /home/ec2-user/ec2-minecraft-scripts/scripts/server-status.js
```

Replace `vXX.XX.X` with the installed Node.js version. The `--env-file` option requires Node.js 20.6.0 or later.

### Run automatically with cron

To refresh the server status every minute, open the `ec2-user` crontab with `crontab -e` and add this as a single line:

```cron
* * * * * /home/ec2-user/.nvm/versions/node/vXX.XX.X/bin/node --env-file=/home/ec2-user/ec2-minecraft-scripts/.env /home/ec2-user/ec2-minecraft-scripts/scripts/server-status.js >> /home/ec2-user/ec2-minecraft-scripts/server-status.log 2>&1
```

Use the actual Node.js version directory. Confirm cron is running with `sudo systemctl enable --now crond`. Check the job output with:

```bash
tail -n 20 /home/ec2-user/ec2-minecraft-scripts/server-status.log
```

## Logs and useful commands

| What | Command |
| --- | --- |
| Minecraft server log | `sudo journalctl -u minecraft -f` |
| Server service status | `sudo systemctl status minecraft` |
| Stats sync runs | `tail -f /home/ec2-user/ec2-minecraft-scripts/sync.log` |
| Server status sync runs | `tail -f /home/ec2-user/ec2-minecraft-scripts/server-status.log` |
| Cron launched the stats job | `sudo journalctl -u crond --since "10 minutes ago" \| grep ec2-user` |
| Your crontabs | `crontab -l` (`ec2-user`, stats and status) and `sudo crontab -l` (root, auto-shutdown) |
| Auto-shutdown idle counter | `cat /tmp/mc_idle_count` |
| Auto-shutdown triggered a shutdown | `sudo journalctl \| grep "Minecraft Auto-Shutdown"` |
| World and server backups | `sudo ./scripts/backups.sh list` or `ls -lh /opt/minecraft/backups` |

## Updating the scripts

```bash
cd /home/ec2-user/ec2-minecraft-scripts
git pull
npm install --omit=dev
```

The next cron run uses the updated stats script. No Minecraft server restart is required.

## Safety notes

- `reset-world.sh` deletes the current world. It saves a backup first, but confirm it exists before relying on it, and keep copies off the instance (for example in S3).
- `auto-shutdown.sh` powers off the machine. Do not run it by hand while you are working on the server, and remove its cron entry if you need the instance to stay up (for example during maintenance).
- Try changes on a throwaway instance or a copy of the world before running them on the production server.
- Only download server jars and mods from official sources over HTTPS.

## Contributing

Project conventions and best practices are described in [`CLAUDE.md`](CLAUDE.md). All files must be written in English, and this README should be updated whenever a script's behavior or configuration changes.
