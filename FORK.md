# About this fork

This is a fork of [EspGCreunix/Space-Engineers-2-Pterodactyl-Egg](https://github.com/EspGCreunix/Space-Engineers-2-Pterodactyl-Egg) with fixes for running it on **Pelican Panel** / Pterodactyl on Linux.

German version: [FORK.de.md](FORK.de.md)

## Changes compared to upstream

| Area | Change |
|---|---|
| Installer | Upstream was renamed from `se2online-pterodactyl`; its installer could no longer unpack the project (`Could not unpack project sources`). All download URLs now point to this fork. |
| Runtime image | `ghcr.io/meigrafd/se2online-pulsar:latest`, built by `.github/workflows/publish-image.yml`. The entrypoint fetches the start script from this fork. |
| `run-se2online-pulsar.sh` | Safe Steam login, console log mirroring, clean stop (see below). |
| `Y51_SE2Online/` | Current SE2 Online plugin (upstream egg: 0.18.3) with the Linux headless changes, kept up to date by a GitHub Action and shipped in the image. |
| `.github/workflows/update-plugin.yml` | Checks every 15 minutes for a new SE2 Online version and new LinuxCompat commits, updates `Y51_SE2Online/` and `linux-compat2/` and builds a new image. |
| `tools/update-se2online-plugin.sh` | Updates a plugin folder to the latest SE2 Online version (used by the workflow; also usable by hand on the host). |
| `patches/se2online-linux-headless.patch` | The Linux headless changes as a patch against the current SE2 Online version. |
| `linux-compat2/` | LinuxCompat source ([CometWorks/linux-compat2](https://github.com/CometWorks/linux-compat2)) plus the local fixes, shipped in the image. |
| `tools/update-linux-compat.sh`, `patches/linux-compat/` | Updates `linux-compat2/` from upstream and applies fixes that upstream has not released yet (e.g. after a game update). |

## Setup

1. Import `egg-se2online-pterodactyl.json` into the panel (or, for an existing egg, set the Docker image and the install script from that file).
2. Create the server as described in [README.md](README.md). The startup command stays `bash ./run-se2online-pulsar.sh`.

Existing servers: the entrypoint replaces `run-se2online-pulsar.sh` on every start with the version from this fork, and the start script installs the plugin from the image (see below).

## Start script `run-se2online-pulsar.sh`

**Steam login with special characters**
- Username and password are no longer passed on the SteamCMD command line, where characters like `$ ! ; ' ( ) { } :` got mangled.
- They are written to a small SteamCMD script in `/tmp`, readable by the server user only and deleted right after the update. It never touches the persistent volume.
- If the password shows up in the update log, it is replaced with `********`. The game process does not receive the Steam credentials.

**Login via the console (recommended)**
- `STEAM_PASSWORD` may be left empty. SteamCMD then asks for the password and the Steam Guard code in the console.
- A complete install is detected via Steam's manifest (`appmanifest_1133870.acf`, `StateFlags` = `4`).
- Steam caches the login; afterwards the username alone is enough.

**Panel detects "server running"**
- SE2 Online writes its messages to `dedicated-console.jsonl` instead of the console, so the server stayed on "Starting".
- The script follows that file and prints every new line as `[Level] message`, including `dedicated: configuration loaded from …`.

**Clean stop**
- Pulsar ends the game with SIGKILL after saving (by design, see LinuxCompat's `LinuxProcessTermination`).
- After a panel stop the script reports "Server stopped normally" and exits with 0 instead of 137. A real crash keeps its exit code.

**Safe to replace while running** – the whole script is wrapped in `{ … }`, so bash reads it completely before running.

## Automatic plugin updates

Players can only join with **exactly** the server's SE2 Online version, so the server has to follow new releases quickly.

1. The workflow **Update SE2 Online plugin** (`.github/workflows/update-plugin.yml`) runs every 15 minutes (GitHub may delay or skip scheduled runs, so it can take longer; start it manually if you are in a hurry). It downloads [yellow5111/SE2Online](https://github.com/yellow5111/SE2Online), and if the version changed it applies the Linux patch, commits `Y51_SE2Online/` and builds a new image `ghcr.io/meigrafd/se2online-pulsar:latest` (also tagged `plugin-<version>`).
2. On each start, Wings pulls the current image. `run-se2online-pulsar.sh` compares the plugin in the image with the one in the server volume and, if they differ, replaces it. The old folder is kept as `Y51_SE2Online.bak-<version>-<date>` (newest 3).
3. So after a new release: wait for the workflow (or start it by hand), then **restart the server**. A Pelican schedule with a daily restart makes this fully automatic.

**Start by hand:** GitHub → *Actions* → *Update SE2 Online plugin* → *Run workflow*. Options: `ref` (SE2Online branch/tag/commit, default `main`), `force` (reinstall even if the version is the same, or upstream added new engine components), `rebuild` (build the image even without a plugin change).

**If the workflow fails:** usually the Linux patch no longer fits the new upstream code, or upstream added engine components that the patch must register. Nothing is changed and the server keeps the previous version; GitHub sends a notification. The patch then has to be ported by hand (apply with rejects, fix, regenerate `patches/…` and the copy embedded in `tools/update-se2online-plugin.sh`).

**Opt out:** set the environment variable `SE2_PLUGIN_SYNC=0` for a server to keep hand-managed `Y51_SE2Online` and `CometWorks/linux-compat2` folders.

**Rollback:** run the old image tag (`ghcr.io/meigrafd/se2online-pulsar:plugin-<version>`) as the server's Docker image, or stop the server and move a `Y51_SE2Online.bak-…` folder back with `SE2_PLUGIN_SYNC=0`.

### LinuxCompat

LinuxCompat makes SE2 run on Linux; Pulsar compiles it from source on every start. SteamCMD updates the game on every start too, and a game update can change interfaces that LinuxCompat implements. Pulsar then stops with `Failed to build LinuxCompat … does not implement interface member …` until LinuxCompat is adapted.

- The same workflow keeps `linux-compat2/` current: it downloads [CometWorks/linux-compat2](https://github.com/CometWorks/linux-compat2) (`main`, or the input `linux_compat_ref`) and applies the patches in `patches/linux-compat/`.
- The image carries it in `/opt/se2online/linux-compat2`; the start script replaces `CometWorks/linux-compat2` in the volume when it differs (backup `linux-compat2.bak-<version>-<date>`, newest 3).
- **When a game update breaks LinuxCompat** and upstream has no fix yet: put the fix as a patch (paths `a/ClientPlugin/…`, e.g. from an open upstream pull request: `gh pr diff <number> -R CometWorks/linux-compat2`) into `patches/linux-compat/` and push. Start the patch with a line `Upstream-PR: CometWorks/linux-compat2#<number>` (see [patches/linux-compat/README.md](patches/linux-compat/README.md)). The next workflow run builds a new image; restart the server.
- Once that pull request is merged, or upstream contains the fix unchanged, the tool skips the patch and reports that it can be deleted. A patch that fits none of this makes the workflow fail (LinuxCompat stays as it is; SE2 Online plugin updates still go through).

## Plugin changes

Changes against upstream [yellow5111/SE2Online](https://github.com/yellow5111/SE2Online):

| File | Change |
|---|---|
| `Dedicated/HeadlessEngine.cs` | On Linux, use LinuxCompat platform components instead of the Windows ones |
| `MpPlugin.cs` | Register the plugin's engine components explicitly for Linux headless mode |
| `Engine/OwnStories.cs`, `Engine/Y51PeerTransport.cs` | Turn toolbar requests with modded blocks into a form the server accepts |
| `Dedicated/DockUnload.cs` (new), `KeenNetcode/HostWorld.cs`, `Dedicated/DedicatedConfig.cs` | Optional auto-unload of docked ships (`AutoUnloadDockedShips`) |
| `Y51_SE2Online.csproj`, `Y51_SE2Online.xml` | Build settings and plugin descriptor for Pulsar on Linux |

## Update script `tools/update-se2online-plugin.sh`

Normally not needed (the workflow uses it). By hand: run it on the Docker host as root, with the game server **stopped** and `SE2_PLUGIN_SYNC=0` set, otherwise the next start replaces the folder with the image's plugin again:

```bash
apt install curl tar patch                                     # if missing
bash update-se2online-plugin.sh /path/to/server/volume          # latest version
bash update-se2online-plugin.sh /path/to/server/volume <commit> # specific commit
```

The server volume is the folder that contains `Y51_SE2Online`. Options: `-y` no confirmation, `-f` run even if the version is the same or new engine components were found.

Steps: download and compare versions → stop if upstream added unknown engine components → dry run, then apply the Linux patch (embedded in the script, identical to `patches/…`) → verify `Pulsar/VRage.Library.Generator.dll` → keep the old folder as `Y51_SE2Online.bak-<version>-<date>`. The script prints the rollback command at the end. The first start after an update takes longer because Pulsar recompiles the plugin.

## Known limitations

- **`"` in the Steam password:** SteamCMD cannot read it. Leave the password empty and type it into the console.
- **Non-ASCII characters (`ä ö ü ß § €`)** in the password probably fail (SteamCMD runs without a UTF-8 locale).
- **Username:** use the Steam account name, not the e-mail or display name.
- **Plugin builds:** the workflow cannot compile the plugin (needs the game files). The first server start after an update shows whether Pulsar builds it; if not, roll back (see above).
- After the first successful start, clear the panel variable **Starting Scenario**, otherwise a restart may create a new world.

## Troubleshooting

| Symptom | Cause / fix |
|---|---|
| Console stops after `Cached credentials not found.` | SteamCMD waits for the password: type it and press Enter |
| `Invalid Password` although it is correct | Check for special characters (see above) |
| Server stays on "Starting" | First start with a new world takes long; check that the current start script is used |
| `Killed` on stop | Normal, this is how Pulsar exits. The world is saved first (`durable native save completed`) |
| Exit code 1 right after `SteamAPI_Init`; `pulsar/Modern/info.log` shows `Failed to build LinuxCompat` | A game update changed LinuxCompat's interfaces, see [LinuxCompat](#linuxcompat) |

## Licenses

- Egg: MIT, see [LICENSE](LICENSE).
- SE2 Online: see [Y51_SE2Online/LICENSE](Y51_SE2Online/LICENSE). Modifying and redistributing is allowed, but only free of charge and with the license text included.
- LinuxCompat: AGPL-3.0, see [linux-compat2/LICENSE](linux-compat2/LICENSE); the local changes are in `patches/linux-compat/`.
