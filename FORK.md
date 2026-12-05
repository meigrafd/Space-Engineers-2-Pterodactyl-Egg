# About this fork

This is a fork of [EspGCreunix/Space-Engineers-2-Pterodactyl-Egg](https://github.com/EspGCreunix/Space-Engineers-2-Pterodactyl-Egg) with fixes for running it on **Pelican Panel** / Pterodactyl on Linux.

German version: [FORK.de.md](FORK.de.md)

## Changes compared to upstream

| Area | Change |
|---|---|
| Installer | Upstream was renamed from `se2online-pterodactyl`; its installer could no longer unpack the project (`Could not unpack project sources`). All download URLs now point to this fork. |
| Runtime image | `ghcr.io/meigrafd/se2online-pulsar:latest`, built by `.github/workflows/publish-image.yml`. The entrypoint fetches the start script from this fork. |
| `run-se2online-pulsar.sh` | Safe Steam login, console log mirroring, clean stop (see below). |
| `Y51_SE2Online/` | SE2 Online plugin **0.18.14** (upstream egg: 0.18.3) with the Linux headless changes. |
| `tools/update-se2online-plugin.sh` | Updates the plugin of an existing server to the latest SE2 Online version. |
| `patches/se2online-linux-headless.patch` | The Linux headless changes as a patch against SE2 Online 0.18.14. |

## Setup

1. Import `egg-se2online-pterodactyl.json` into the panel (or, for an existing egg, set the Docker image and the install script from that file).
2. Create the server as described in [README.md](README.md). The startup command stays `bash ./run-se2online-pulsar.sh`.

Existing servers: the entrypoint replaces `run-se2online-pulsar.sh` on every start with the version from this fork. The installer does **not** overwrite an existing `Y51_SE2Online` folder; use the update script (below) for that.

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

## Plugin 0.18.14

Players can only join with **exactly** the server's SE2 Online version. Changes against upstream [yellow5111/SE2Online](https://github.com/yellow5111/SE2Online):

| File | Change |
|---|---|
| `Dedicated/HeadlessEngine.cs` | On Linux, use LinuxCompat platform components instead of the Windows ones |
| `MpPlugin.cs` | Register the plugin's engine components explicitly for Linux headless mode |
| `Engine/OwnStories.cs`, `Engine/Y51PeerTransport.cs` | Turn toolbar requests with modded blocks into a form the server accepts |
| `Dedicated/DockUnload.cs` (new), `KeenNetcode/HostWorld.cs`, `Dedicated/DedicatedConfig.cs` | Optional auto-unload of docked ships (`AutoUnloadDockedShips`) |
| `Y51_SE2Online.csproj`, `Y51_SE2Online.xml` | Build settings and plugin descriptor for Pulsar on Linux |

## Update script `tools/update-se2online-plugin.sh`

Run it on the Docker host as root, with the game server **stopped**:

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
- **Plugin 0.18.14:** not yet compile-tested here; the first server start shows whether Pulsar builds it.
- After the first successful start, clear the panel variable **Starting Scenario**, otherwise a restart may create a new world.

## Troubleshooting

| Symptom | Cause / fix |
|---|---|
| Console stops after `Cached credentials not found.` | SteamCMD waits for the password: type it and press Enter |
| `Invalid Password` although it is correct | Check for special characters (see above) |
| Server stays on "Starting" | First start with a new world takes long; check that the current start script is used |
| `Killed` on stop | Normal, this is how Pulsar exits. The world is saved first (`durable native save completed`) |

## Licenses

- Egg: MIT, see [LICENSE](LICENSE).
- SE2 Online: see [Y51_SE2Online/LICENSE](Y51_SE2Online/LICENSE). Modifying and redistributing is allowed, but only free of charge and with the license text included.
