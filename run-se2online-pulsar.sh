#!/usr/bin/env bash
# Everything is wrapped in { ... } so bash reads the whole file before running it.
# Replacing this file while the server runs then cannot break the running copy.
{
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GAME2_DIR="${SE2_GAME2_DIR:-$ROOT/steamapps/common/SpaceEngineers2/Game2}"
GAME_ROOT="${SE2_GAME_DIR:-$(dirname "$GAME2_DIR")}"
PULSAR_DIR="${SE2_PULSAR_DIR:-$ROOT/pulsar}"
PULSAR_BIN="$PULSAR_DIR/Modern.bin"
CONFIG="${SE2_SERVER_CONFIG:-$ROOT/server.json}"
STEAMCMD_BIN="${STEAMCMD:-/opt/steamcmd/steamcmd.sh}"
# Steam's current bootstrap manifest targets SteamRT64. The bundled wrapper
# otherwise defaults to linux32 on x86_64 and can loop on an unapplied update.
export STEAM_PLATFORM="${STEAM_PLATFORM:-linux64}"

# A user may remove server.json while repairing a broken setup. Recreate a
# safe default atomically, then apply Pterodactyl's Startup variables below.
if [[ ! -f "$CONFIG" ]]; then
  CONFIG_DIR="$(dirname "$CONFIG")"
  mkdir -p "$CONFIG_DIR"
  CONFIG_TMP="$(mktemp "$CONFIG_DIR/.server.json.XXXXXX")"
  cat > "$CONFIG_TMP" <<'JSON'
{
  "SaveId": "",
  "StartContent": "",
  "StartWorkshop": "",
  "WorldName": "Classic Survival 1",
  "EnableAutosave": true,
  "SaveIntervalSeconds": 300,
  "SaveOnExit": true,
  "ShutdownCountdownSeconds": 60,
  "Network": {
    "SessionName": "SE2 Online Server",
    "Password": "",
    "Advertise": true,
    "FriendsOnly": false,
    "AllowDirectIp": true,
    "BindAddress": "0.0.0.0",
    "ListenPort": 27016
  }
}
JSON
  chmod 0644 "$CONFIG_TMP"
  mv -n -- "$CONFIG_TMP" "$CONFIG"
  if [[ -e "$CONFIG_TMP" ]]; then
    rm -f -- "$CONFIG_TMP"
    echo "server.json was created by something else in the meantime; keeping the existing file."
  else
    echo "server.json missing; default configuration recreated at $CONFIG."
  fi
fi

seed_steamcmd_bootstrap_packages() {
  local package_dir="$STEAMCMD_HOME/Steam/package"
  local legacy_package_dir
  local manifest="$package_dir/steam_cmd_steamrt64"
  local name hash tmp cached parsed=0
  local -a cached_packages=()
  local -a legacy_package_dirs=("$ROOT/.steamcmd-home/Steam/package" "$HOME/Steam/package")

  mkdir -p "$package_dir"
  for legacy_package_dir in "${legacy_package_dirs[@]}"; do
    [[ "$legacy_package_dir" != "$package_dir" && -d "$legacy_package_dir" ]] || continue
    shopt -s nullglob
    cached_packages=("$legacy_package_dir"/*)
    shopt -u nullglob
    for cached in "${cached_packages[@]}"; do
      [[ -f "$cached" ]] && cp -n "$cached" "$package_dir/"
    done
  done
  if [[ ! -s "$manifest" ]] || ! grep -Fq '"steamrt64"' "$manifest"; then
    tmp="$manifest.download"
    echo "Fetching SteamCMD manifest from client-update.steamstatic.com."
    if ! curl -fsSL --retry 3 --connect-timeout 15 \
      https://client-update.steamstatic.com/steam_cmd_steamrt64 -o "$tmp"; then
      rm -f "$tmp"
      echo "ERROR: could not fetch the SteamCMD manifest."
      return 1
    fi
    mv -f "$tmp" "$manifest"
  fi

  while IFS=$'\t' read -r name hash; do
    [[ -n "$name" && -n "$hash" ]] || continue
    ((parsed += 1))
    tmp="$package_dir/$name.download"
    if [[ -f "$package_dir/$name" ]] && \
       printf '%s  %s\n' "$hash" "$package_dir/$name" | sha256sum -c --status; then
      continue
    fi

    echo "Fetching SteamCMD package $name from media.steampowered.com."
    if ! curl -fL --retry 3 --connect-timeout 15 \
      "https://media.steampowered.com/client/$name" -o "$tmp"; then
      rm -f "$tmp"
      echo "ERROR: download failed for $name."
      return 1
    fi
    if ! printf '%s  %s\n' "$hash" "$tmp" | sha256sum -c --status; then
      rm -f "$tmp"
      echo "ERROR: invalid checksum for SteamCMD package $name."
      return 1
    fi
    mv -f "$tmp" "$package_dir/$name"
  done < <(awk '
    /^[[:space:]]*"steamcmd_[^"]+"[[:space:]]*$/ {
      package = $1; gsub(/"/, "", package)
      full = ""; fullsha = ""; compressed = ""; compressedsha = ""
      inpkg = 0
      next
    }
    package != "" && /^[[:space:]]*\{[[:space:]]*$/ { inpkg = 1; next }
    inpkg && /^[[:space:]]*"file"[[:space:]]/ { full = $2; gsub(/"/, "", full) }
    inpkg && /^[[:space:]]*"sha2"[[:space:]]/ { fullsha = $2; gsub(/"/, "", fullsha) }
    inpkg && /^[[:space:]]*"zipvz"[[:space:]]/ { compressed = $2; gsub(/"/, "", compressed) }
    inpkg && /^[[:space:]]*"sha2vz"[[:space:]]/ { compressedsha = $2; gsub(/"/, "", compressedsha) }
    inpkg && /^[[:space:]]*}[[:space:]]*$/ {
      if (package ~ /^steamcmd_/) {
        if (compressed != "" && compressedsha != "") print compressed "\t" compressedsha
        else if (full != "" && fullsha != "") print full "\t" fullsha
      }
      package = ""; inpkg = 0
    }
  ' "$manifest")

  if [[ "$parsed" -eq 0 ]]; then
    echo "ERROR: no usable SteamCMD package found in the manifest."
    return 1
  fi
  echo "SteamCMD bootstrap packages verified: $parsed."
}

# SteamCMD writes into the existing game folder. Keep its app manifest and update
# metadata on the persistent Pterodactyl volume so later starts only fetch deltas.
UPDATE_BLOCKED="$ROOT/.steamcmd-update-blocked"
UPDATE_LOG="$ROOT/.steamcmd-update.log"
UPDATE_RETRY_COOLDOWN_SECONDS="${STEAMCMD_RETRY_COOLDOWN_SECONDS:-900}"
STEAM_ACCOUNT_ID="anonymous"
if [[ -n "${STEAM_USERNAME:-}" ]]; then
  STEAM_ACCOUNT_ID="$(printf '%s' "$STEAM_USERNAME" | sha256sum | cut -c1-16)"
fi
STEAMCMD_BOOTSTRAP_ID="${STEAMCMD_BUILD_ID:-unknown}-${STEAM_PLATFORM}-isolated-home-6-${STEAM_ACCOUNT_ID}"
if [[ -e "$UPDATE_BLOCKED" ]]; then
  BLOCKED_BUILD_ID="$(cat "$UPDATE_BLOCKED" 2>/dev/null || true)"
  if [[ "$BLOCKED_BUILD_ID" == "$STEAMCMD_BOOTSTRAP_ID" ]]; then
    BLOCKED_AT="$(sed -n '2p' "$UPDATE_BLOCKED" 2>/dev/null || true)"
    NOW="$(date +%s)"
    if [[ "$BLOCKED_AT" =~ ^[0-9]+$ ]] && (( NOW - BLOCKED_AT < UPDATE_RETRY_COOLDOWN_SECONDS )); then
      RETRY_IN=$((UPDATE_RETRY_COOLDOWN_SECONDS - (NOW - BLOCKED_AT)))
      echo "ERROR: previous Steam attempt failed; automatic retry in about $(( (RETRY_IN + 59) / 60 )) min."
      echo "Changing the Steam account or the image allows an immediate retry. Log: $UPDATE_LOG"
      exit 0
    fi
    echo "Cooldown elapsed; retrying Steam automatically."
    rm -f "$UPDATE_BLOCKED"
  fi
  if [[ -e "$UPDATE_BLOCKED" ]]; then
    echo "New image or Steam account detected; update retry allowed."
    rm -f "$UPDATE_BLOCKED"
  fi
fi
if [[ ! -x "$STEAMCMD_BIN" ]]; then
  echo "ERROR: SteamCMD missing from the image ($STEAMCMD_BIN). Rebuild the local Docker image."
  exit 2
fi
# Pterodactyl runs this image with a read-only root filesystem. SteamCMD's
# self-updater must replace files beside its executable. Keep its writable copy
# on the persistent server volume (the container's /tmp can be very small).
STEAMCMD_IMAGE_BIN="$STEAMCMD_BIN"
STEAMCMD_RUNTIME_BIN="$ROOT/.steamcmd-runtime"
STEAMCMD_IMAGE_BUILD_ID="${STEAMCMD_BUILD_ID:-unknown}"
STEAMCMD_IMAGE_BUILD_MARKER="$STEAMCMD_RUNTIME_BIN/.image-build-id"
if [[ ! -x "$STEAMCMD_RUNTIME_BIN/steamcmd.sh" ]] || \
   [[ "$(cat "$STEAMCMD_IMAGE_BUILD_MARKER" 2>/dev/null || true)" != "$STEAMCMD_IMAGE_BUILD_ID" ]]; then
  echo "Initializing SteamCMD in the server's persistent volume."
  mkdir -p "$STEAMCMD_RUNTIME_BIN"
  cp -R "$(dirname "$STEAMCMD_IMAGE_BIN")/." "$STEAMCMD_RUNTIME_BIN/"
  printf '%s\n' "$STEAMCMD_IMAGE_BUILD_ID" > "$STEAMCMD_IMAGE_BUILD_MARKER"
fi
STEAMCMD_BIN="$STEAMCMD_RUNTIME_BIN/steamcmd.sh"
mkdir -p "$GAME_ROOT" "$ROOT/.home"
export HOME="${HOME:-$ROOT/.home}"
mkdir -p "$HOME"

# SteamAPI looks in the user's sdk64 directory. The redistributable library is
# installed by SteamCMD in the image; seed it into the persistent container home.
STEAM_CLIENT_SOURCE="${STEAM_CLIENT_SOURCE:-/opt/steamcmd/linux64/steamclient.so}"
if [[ -f "$STEAM_CLIENT_SOURCE" && ! -f "$HOME/.steam/sdk64/steamclient.so" ]]; then
  mkdir -p "$HOME/.steam/sdk64"
  cp "$STEAM_CLIENT_SOURCE" "$HOME/.steam/sdk64/steamclient.so"
fi

# If the Windows Steam library manifest was copied to the existing server's
# steamapps root, seed SteamCMD's manifest in the selected install folder.
SOURCE_MANIFEST="$ROOT/steamapps/appmanifest_1133870.acf"
TARGET_MANIFEST="$GAME_ROOT/steamapps/appmanifest_1133870.acf"
if [[ -f "$SOURCE_MANIFEST" && ! -f "$TARGET_MANIFEST" ]]; then
  mkdir -p "$(dirname "$TARGET_MANIFEST")"
  cp "$SOURCE_MANIFEST" "$TARGET_MANIFEST"
fi

echo "Checking SE2 (AppID 1133870) via Steam in $GAME_ROOT; no secondary game folder."
echo "SteamCMD platform: $STEAM_PLATFORM"
: > "$UPDATE_LOG"
STEAMCMD_OK=0
STEAM_NO_PROMPT=1

# Credentials are NOT passed on the SteamCMD command line. Special characters
# ($ ! ; ' ( ) { } : spaces ...) get mangled there. Instead they go into a
# private SteamCMD script file where every value is wrapped in double quotes.
# The file lives in /tmp only (never on the persistent volume) and is deleted
# right after SteamCMD finishes.
STEAM_USER="${STEAM_USERNAME:-}"
STEAM_PASS="${STEAM_PASSWORD:-}"
STEAM_GUARD="${STEAM_GUARD_CODE:-}"
# Panel fields sometimes carry a trailing CR/newline from copy & paste.
STEAM_USER="${STEAM_USER%$'\r'}"; STEAM_USER="${STEAM_USER%$'\n'}"
STEAM_PASS="${STEAM_PASS%$'\r'}"; STEAM_PASS="${STEAM_PASS%$'\n'}"
STEAM_GUARD="${STEAM_GUARD//[[:space:]]/}"

steam_value_ok() {
  # SteamCMD's script parser has no escape for a double quote inside a quoted
  # value, and a line break would end the command.
  local name="$1" value="$2"
  if [[ "$value" == *'"'* ]]; then
    echo "ERROR: $name contains a double quote (\"). SteamCMD cannot read that character in any form."
    echo "Either change that character, or leave $name empty and type it into the console when SteamCMD asks (see below)."
    return 1
  fi
  if [[ "$value" == *$'\n'* || "$value" == *$'\r'* ]]; then
    echo "ERROR: $name contains a line break."
    return 1
  fi
  return 0
}

if [[ -n "$STEAM_USER" ]]; then
  steam_value_ok "STEAM_USERNAME" "$STEAM_USER" || exit 2
  steam_value_ok "STEAM_PASSWORD" "$STEAM_PASS" || exit 2
  steam_value_ok "STEAM_GUARD_CODE" "$STEAM_GUARD" || exit 2
  if [[ -z "${STEAMCMD_HOME:-}" ]]; then
    STEAM_ACCOUNT_HOME="$(printf '%s' "$STEAM_USER" | sha256sum | cut -c1-16)"
    export STEAMCMD_HOME="$ROOT/.steamcmd-home/account-$STEAM_ACCOUNT_HOME"
  fi
  if [[ -z "$STEAM_PASS" ]]; then
    # No password in the panel: SteamCMD uses its cached login if one exists,
    # otherwise it asks for the password in the console.
    STEAM_NO_PROMPT=0
    echo "No Steam password set; using the saved Steam login, or SteamCMD will ask for the password in the console."
  fi
  if [[ -z "$STEAM_GUARD" ]]; then
    # Keep stdin interactive so a Steam Guard prompt can be answered from the console.
    STEAM_NO_PROMPT=0
    echo "If Steam Guard asks for a code, type it into the console (or approve the login in the Steam app)."
  fi
  echo "Logging in to Steam as '$STEAM_USER'."
elif [[ -n "$STEAM_PASS" || -n "$STEAM_GUARD" ]]; then
  echo "ERROR: set STEAM_USERNAME together with the password or Steam Guard code."
  exit 2
else
  if [[ -z "${STEAMCMD_HOME:-}" ]]; then
    export STEAMCMD_HOME="$ROOT/.steamcmd-home/anonymous"
  fi
  echo "No Steam account configured; trying anonymous Steam login."
fi
mkdir -p "$STEAMCMD_HOME"
# SteamCMD keeps bootstrap install state in HOME/Steam/package separately from
# its executable under /opt/steamcmd. Seed the verified build-time state into
# each isolated account home, preserving any account-local files already there.
STEAMCMD_IMAGE_PACKAGE="${STEAMCMD_IMAGE_HOME:-/opt/steamcmd-home}/Steam/package"
STEAMCMD_ACCOUNT_PACKAGE="$STEAMCMD_HOME/Steam/package"
if [[ -d "$STEAMCMD_IMAGE_PACKAGE" ]]; then
  mkdir -p "$STEAMCMD_ACCOUNT_PACKAGE"
  cp -an "$STEAMCMD_IMAGE_PACKAGE/." "$STEAMCMD_ACCOUNT_PACKAGE/"
fi

# SteamCMD's updater stalls when its HOME is used directly from the Pterodactyl
# bind mount. Run from a writable temporary copy, then persist account state on
# exit. The game install directory remains on the persistent server volume.
STEAMCMD_PERSISTENT_HOME="$STEAMCMD_HOME"
STEAMCMD_RUNTIME_HOME="$(mktemp -d /tmp/se2-steamcmd-home.XXXXXX)"
cp -R "$STEAMCMD_PERSISTENT_HOME/." "$STEAMCMD_RUNTIME_HOME/"
STEAMCMD_HOME="$STEAMCMD_RUNTIME_HOME"
steamcmd_persist_home() {
  if [[ -n "${STEAMCMD_RUNTIME_HOME:-}" && -d "$STEAMCMD_RUNTIME_HOME" ]]; then
    mkdir -p "$STEAMCMD_PERSISTENT_HOME"
    cp -R "$STEAMCMD_RUNTIME_HOME/." "$STEAMCMD_PERSISTENT_HOME/" || \
      echo "WARNING: could not fully copy SteamCMD state back to $STEAMCMD_PERSISTENT_HOME" >&2
  fi
}
steamcmd_sync_home() {
  if [[ -n "${STEAMCMD_RUNTIME_HOME:-}" && -d "$STEAMCMD_RUNTIME_HOME" ]]; then
    steamcmd_persist_home
    rm -rf -- "$STEAMCMD_RUNTIME_HOME"
  fi
}
trap steamcmd_sync_home EXIT

STEAMCMD_BOOTSTRAP_LOG="$ROOT/.steamcmd-bootstrap.log"
STEAMCMD_WARMUP_MARKER="$STEAMCMD_PERSISTENT_HOME/.warmup-${STEAMCMD_IMAGE_BUILD_ID}-${STEAM_PLATFORM}"
steamcmd_warmup() {
  local warmup_attempt status attempt_log
  : > "$STEAMCMD_BOOTSTRAP_LOG"
  for warmup_attempt in 1 2; do
    attempt_log="$ROOT/.steamcmd-bootstrap-attempt.log"
    : > "$attempt_log"
    echo "Preparing SteamCMD before the game update (step $warmup_attempt/2)."
    set +e
    HOME="$STEAMCMD_HOME" "$STEAMCMD_BIN" +quit 2>&1 | tee -a "$STEAMCMD_BOOTSTRAP_LOG" "$attempt_log"
    status=${PIPESTATUS[0]}
    set -e
    steamcmd_persist_home
    if [[ $status -eq 0 ]] && grep -Fq "Steam Console Client" "$attempt_log"; then
      return 0
    fi
    if [[ $warmup_attempt -eq 1 ]]; then
      echo "SteamCMD did not reach its console yet; checking and recovering its bootstrap packages."
      seed_steamcmd_bootstrap_packages || true
    fi
  done
  return 1
}

# SteamCMD's self-update is checked during app_update too. Warm it up only once
# per image/account/platform; on later starts this avoids an extra SteamCMD
# launch. The app_update retry path below still performs recovery if Valve has
# published a new SteamCMD bootstrap since the marker was written.
if [[ -f "$STEAMCMD_WARMUP_MARKER" ]]; then
  echo "SteamCMD already prepared for this image and account; checking for game updates."
else
  if ! steamcmd_warmup; then
    printf '%s\n%s\n' "$STEAMCMD_BOOTSTRAP_ID" "$(date +%s)" > "$UPDATE_BLOCKED"
    echo "ERROR: SteamCMD did not finish its standalone startup. Log: $STEAMCMD_BOOTSTRAP_LOG"
    exit 0
  fi
  : > "$STEAMCMD_WARMUP_MARKER"
fi

# Private folder for the SteamCMD script holding the credentials.
STEAM_SCRIPT_DIR="$(mktemp -d /tmp/se2-steamlogin.XXXXXX)"
chmod 0700 "$STEAM_SCRIPT_DIR"
STEAM_SCRIPT="$STEAM_SCRIPT_DIR/update.txt"
steam_script_cleanup() {
  rm -rf -- "$STEAM_SCRIPT_DIR" 2>/dev/null || true
}
trap 'steam_script_cleanup; steamcmd_sync_home' EXIT

write_steam_script() {
  local login_line
  if [[ -z "$STEAM_USER" ]]; then
    login_line='login anonymous'
  else
    login_line="login \"$STEAM_USER\""
    if [[ -n "$STEAM_PASS" ]]; then
      login_line+=" \"$STEAM_PASS\""
      [[ -n "$STEAM_GUARD" ]] && login_line+=" \"$STEAM_GUARD\""
    fi
  fi
  (
    umask 077
    {
      printf '@ShutdownOnFailedCommand 1\n'
      [[ "$STEAM_NO_PROMPT" -eq 1 ]] && printf '@NoPromptForPassword 1\n'
      printf '@sSteamCmdForcePlatformType windows\n'
      printf 'force_install_dir "%s"\n' "$GAME_ROOT"
      printf '%s\n' "$login_line"
      printf 'app_update 1133870\n'
      printf 'quit\n'
    } > "$STEAM_SCRIPT"
  )
}

# Remove the password from the log file in case SteamCMD ever echoes it.
scrub_secret_from_log() {
  [[ -n "$STEAM_PASS" && -f "$UPDATE_LOG" ]] || return 0
  SE2_SECRET="$STEAM_PASS" python3 - "$UPDATE_LOG" <<'PY' 2>/dev/null || true
import os, sys
p = sys.argv[1]; s = os.environ["SE2_SECRET"]
with open(p, "r", encoding="utf-8", errors="surrogateescape") as f: data = f.read()
if s in data:
    with open(p, "w", encoding="utf-8", errors="surrogateescape") as f: f.write(data.replace(s, "********"))
PY
}

# Steam marks a complete, up-to-date install with StateFlags "4" in the app manifest.
app_fully_installed() {
  local m="$GAME_ROOT/steamapps/appmanifest_1133870.acf"
  [[ -f "$m" ]] && grep -Eq '"StateFlags"[[:space:]]+"4"' "$m"
}

for attempt in 1 2; do
  if [[ $attempt -eq 2 ]]; then
    echo "SteamCMD exited without confirming SE2; one more attempt after its self-update."
  fi
  write_steam_script
  set +e
  if [[ "$STEAM_NO_PROMPT" -eq 1 ]]; then
    HOME="$STEAMCMD_HOME" "$STEAMCMD_BIN" +runscript "$STEAM_SCRIPT" 2>&1 | tee -a "$UPDATE_LOG"
    STEAMCMD_STATUS=${PIPESTATUS[0]}
  else
    # Interactive mode (password and/or Steam Guard typed into the console).
    # SteamCMD must talk to the console directly: through a pipe its
    # "password:" / "Steam Guard code:" prompt stays invisible and it seems to hang.
    echo "=================================================================="
    echo " Interactive Steam login. If nothing happens after"
    echo " 'Cached credentials not found.', SteamCMD is waiting for input:"
    echo " type your Steam PASSWORD into the console and press Enter,"
    echo " then the Steam Guard code if asked (or approve in the Steam app)."
    echo "=================================================================="
    echo "(interactive SteamCMD run; output is shown in the console only)" >> "$UPDATE_LOG"
    HOME="$STEAMCMD_HOME" "$STEAMCMD_BIN" +runscript "$STEAM_SCRIPT"
    STEAMCMD_STATUS=$?
    echo "Steam Console Client (interactive run)" >> "$UPDATE_LOG"
  fi
  set -e
  rm -f -- "$STEAM_SCRIPT"
  scrub_secret_from_log
  steamcmd_persist_home
  if [[ $STEAMCMD_STATUS -eq 0 ]] && { grep -Fq "Success! App '1133870'" "$UPDATE_LOG" || app_fully_installed; }; then
    STEAMCMD_OK=1
    break
  fi
  # SteamCMD may exit after its own first-run update or a transient download
  # failure without confirming app_update. Retry once in this same container.
  if [[ $attempt -eq 1 ]]; then
    # SteamCMD's bootstrap currently points at a broken Akamai DNS alias on
    # some networks. If it exited before opening its console, fetch its
    # signed-by-hash bootstrap packages from Steam's reachable media mirror.
    if ! grep -Fq "Steam Console Client" "$UPDATE_LOG"; then
      seed_steamcmd_bootstrap_packages || true
      if ! steamcmd_warmup; then
        printf '%s\n%s\n' "$STEAMCMD_BOOTSTRAP_ID" "$(date +%s)" > "$UPDATE_BLOCKED"
        echo "ERROR: SteamCMD did not finish its bootstrap update after recovering packages. Log: $STEAMCMD_BOOTSTRAP_LOG"
        exit 0
      fi
    fi
    continue
  fi
  break
done
if [[ $STEAMCMD_OK -ne 1 ]]; then
  printf '%s\n%s\n' "$STEAMCMD_BOOTSTRAP_ID" "$(date +%s)" > "$UPDATE_BLOCKED"
  echo "ERROR: SteamCMD did not confirm the update. Not starting the server to avoid an incomplete install and restart loops."
  echo "See $UPDATE_LOG; automatic retry after 15 min, or immediately after changing the image or Steam account."
  exit 0
fi
rm -f "$UPDATE_BLOCKED"
steam_script_cleanup
# The game process does not need the Steam credentials; keep them out of its environment.
unset STEAM_PASSWORD STEAM_GUARD_CODE STEAM_PASS STEAM_GUARD

for f in "$PULSAR_BIN" "$GAME2_DIR/SpaceEngineers2.exe" "$GAME2_DIR/SpaceEngineers2.dll" "$GAME2_DIR/VRage.Core.dll" "$CONFIG"; do
  if [[ ! -f "$f" ]]; then echo "ERROR: required file missing: $f"; exit 2; fi
done
if [[ ! -x "$PULSAR_BIN" ]]; then echo "ERROR: Modern.bin is not executable. Extract Pulsar for Linux and keep its execute permission."; exit 2; fi

# The image carries the current SE2 Online plugin (patched for Linux) and the
# matching LinuxCompat source in /opt/se2online, each with a content id. If a
# copy in the volume came from a different image, replace it, so a new image
# plus a restart is all an update needs. The old folder is kept as
# <folder>.bak-<version>-<date> (newest 3). Set SE2_PLUGIN_SYNC=0 to manage
# both folders by hand.
plugin_version() { sed -n 's/.*Version = "\([0-9.]*\)".*/\1/p' "$1/CurrentBundle.cs" 2>/dev/null | head -1; }
linux_compat_version() { sed -n 's:.*<Version>\(.*\)</Version>.*:\1:p' "$1/Directory.Build.props" 2>/dev/null | head -1; }
# sync_from_image <label> <image dir> <volume dir> <file that must exist> <version function>
sync_from_image() {
  local label="$1" image_dir="$2" volume_dir="$3" marker="$4" version_fn="$5"
  local image_id volume_id old_version new_version stage backup old
  local -a backups
  [[ -f "$image_dir/$marker" && -s "$image_dir.id" ]] || return 0
  image_id="$(cat "$image_dir.id")"
  volume_id="$(cat "$volume_dir/.image-plugin-id" 2>/dev/null || true)"
  [[ "$image_id" != "$volume_id" ]] || return 0
  old_version="$("$version_fn" "$volume_dir")"
  new_version="$("$version_fn" "$image_dir")"
  echo "Installing $label ${new_version:-unknown} from the image (was ${old_version:-none})..."
  mkdir -p "$(dirname "$volume_dir")"
  stage="$(mktemp -d "$(dirname "$volume_dir")/.$(basename "$volume_dir").new.XXXXXX")"
  cp -R "$image_dir/." "$stage/"
  printf '%s\n' "$image_id" > "$stage/.image-plugin-id"
  chmod -R u+rwX "$stage"
  if [[ -e "$volume_dir" ]]; then
    backup="$volume_dir.bak-${old_version:-old}-$(date +%Y%m%d-%H%M%S)"
    mv -- "$volume_dir" "$backup"
    echo "Previous $label kept in $backup"
  fi
  mv -- "$stage" "$volume_dir"
  # Keep only the newest 3 backups.
  mapfile -t backups < <(ls -1dt "$volume_dir".bak-* 2>/dev/null || true)
  for old in "${backups[@]:3}"; do rm -rf -- "$old"; done
  echo "$label ${new_version:-unknown} installed; Pulsar recompiles it on this start (takes longer)."
}
if [[ "${SE2_PLUGIN_SYNC:-1}" == "0" ]]; then
  echo "Plugin sync disabled (SE2_PLUGIN_SYNC=0); using Y51_SE2Online and CometWorks/linux-compat2 as they are."
else
  sync_from_image "SE2 Online plugin" "${SE2_IMAGE_PLUGIN_DIR:-/opt/se2online/Y51_SE2Online}" \
    "$ROOT/Y51_SE2Online" Y51_SE2Online.xml plugin_version
  sync_from_image "LinuxCompat" "${SE2_IMAGE_LINUX_COMPAT_DIR:-/opt/se2online/linux-compat2}" \
    "$ROOT/CometWorks/linux-compat2" ClientPlugin/ClientPlugin.xml linux_compat_version
fi

if [[ ! -f "$ROOT/Y51_SE2Online/Y51_SE2Online.xml" ]]; then echo "ERROR: local Y51 descriptor missing."; exit 2; fi

# Wings exposes the primary Pterodactyl allocation as SERVER_PORT. Keep the
# dedicated server's listen port in sync on every boot, including after a user
# changes the allocation in the panel.
if [[ -n "${SERVER_PORT:-}" ]]; then
  if [[ ! "$SERVER_PORT" =~ ^[0-9]{1,5}$ ]] || (( SERVER_PORT < 1 || SERVER_PORT > 65534 )); then
    echo "ERROR: SERVER_PORT must be between 1 and 65534 so the next port stays free for queries. Got: '$SERVER_PORT'."
    exit 2
  fi
  CONFIG_TMP="$(mktemp)"
  if ! awk -v port="$SERVER_PORT" '
    /^[[:space:]]*"Network"[[:space:]]*:[[:space:]]*\{/ { in_network=1 }
    in_network && /^[[:space:]]*"ListenPort"[[:space:]]*:/ {
      if (sub(/:[[:space:]]*[0-9]+/, ": " port) != 1) exit 42
      found++
    }
    in_network && /^[[:space:]]*}[[:space:]]*,?[[:space:]]*$/ { in_network=0 }
    { print }
    END { if (found != 1) exit 42 }
  ' "$CONFIG" > "$CONFIG_TMP"; then
    rm -f "$CONFIG_TMP"
    echo "ERROR: could not find exactly one Network.ListenPort in $CONFIG; configuration left unchanged."
    exit 2
  fi
  cat "$CONFIG_TMP" > "$CONFIG"
  rm -f "$CONFIG_TMP"
  echo "Network.ListenPort synced with the panel allocation: $SERVER_PORT (expected query port: $((SERVER_PORT + 1)))."
fi

# Apply the Pterodactyl Startup choices to the dedicated config. Session mode
# is stored in the world's GameModeObjectBuilder; StartContent is only a seed
# for creating a new world and remains empty by default to preserve old saves.
if ! command -v python3 >/dev/null 2>&1; then
  echo "ERROR: python3 is missing from the image; cannot apply game variables."
  exit 2
fi
SE2_GAME_MODE="${SE2_GAME_MODE:-Survival}"
SE2_SERVER_NAME="${SE2_SERVER_NAME:-}"
# This is the game join password only. Never fall back to STEAM_PASSWORD:
# Steam credentials are used exclusively by SteamCMD above.
SE2_SERVER_PASSWORD="${SE2_SERVER_PASSWORD:-}"
SE2_ADMIN_STEAM_IDS="${SE2_ADMIN_STEAM_IDS:-}"
SE2_START_CONTENT="${SE2_START_CONTENT:-}"
SE2_VANILLA_RESPAWN_SHIPS="${SE2_VANILLA_RESPAWN_SHIPS:-0}"
SE2_BLOCK_PROGRESSION="${SE2_BLOCK_PROGRESSION:-0}"
SE2_WORKER_THREADS="${SE2_WORKER_THREADS:-0}"
SE2_CATCH_UP_MS="${SE2_CATCH_UP_MS:-1000}"
SE2_SERVER_PASSWORD="$SE2_SERVER_PASSWORD" python3 - "$CONFIG" "$SE2_GAME_MODE" "$SE2_SERVER_NAME" "$SE2_ADMIN_STEAM_IDS" "$SE2_START_CONTENT" "$SE2_VANILLA_RESPAWN_SHIPS" "$SE2_BLOCK_PROGRESSION" "$SE2_WORKER_THREADS" "$SE2_CATCH_UP_MS" <<'PY'
import json, os, re, sys, tempfile

path, mode, server_name, admin_ids_raw, start_content, vanilla_ships, block_progression, worker_threads_raw, catch_up_raw = sys.argv[1:]
server_password = os.environ.get("SE2_SERVER_PASSWORD", "")
if mode not in ("Survival", "Creative"):
    raise SystemExit("ERROR: SE2_GAME_MODE must be Survival or Creative.")
if len(server_name) > 100 or any(ord(ch) < 32 or ord(ch) == 127 for ch in server_name):
    raise SystemExit("ERROR: SE2_SERVER_NAME must be at most 100 characters without line breaks; leave empty to keep Network.SessionName from server.json.")
if len(server_password) > 64 or any(ord(ch) < 32 or ord(ch) == 127 for ch in server_password):
    raise SystemExit("ERROR: SE2_SERVER_PASSWORD must be at most 64 characters without control characters.")
admin_ids = [item for item in re.split(r"[,;\s]+", admin_ids_raw.strip()) if item]
if any(not re.fullmatch(r"7656119\d{10}", item) for item in admin_ids):
    raise SystemExit("ERROR: SE2_ADMIN_STEAM_IDS must contain comma-separated 17-digit SteamID64 values starting with 7656119.")
admin_ids = list(dict.fromkeys(admin_ids))
if vanilla_ships.lower() not in ("0", "1", "false", "true", "off", "on"):
    raise SystemExit("ERROR: SE2_VANILLA_RESPAWN_SHIPS must be 0/1 or true/false.")
if block_progression.lower() not in ("0", "1", "false", "true", "off", "on"):
    raise SystemExit("ERROR: SE2_BLOCK_PROGRESSION must be 0/1 or true/false.")
try:
    worker_threads = int(worker_threads_raw)
    catch_up_ms = int(catch_up_raw)
except ValueError:
    raise SystemExit("ERROR: SE2_WORKER_THREADS and SE2_CATCH_UP_MS must be integers.")
if not 0 <= worker_threads <= 256:
    raise SystemExit("ERROR: SE2_WORKER_THREADS must be between 0 (automatic) and 256.")
if not 0 <= catch_up_ms <= 10000:
    raise SystemExit("ERROR: SE2_CATCH_UP_MS must be between 0 and 10000; 0 disables catch-up beyond Keen's native threshold.")
with open(path, "r", encoding="utf-8") as f:
    cfg = json.load(f)
if start_content and cfg.get("SaveId", "").strip():
    raise SystemExit("ERROR: SE2_START_CONTENT cannot be combined with SaveId; clear SaveId to start a new scenario.")
cfg["StartContent"] = start_content
# Admins belong in the permission system's Admin group, not in the stronger
# OwnerSteamIds bypass list. Keep that list empty when migrating old egg values.
cfg["OwnerSteamIds"] = []
cfg["WorkerThreads"] = worker_threads
cfg["CatchUpMs"] = catch_up_ms
cfg.setdefault("SessionSettings", {})
builder = cfg["SessionSettings"].setdefault(
    "Keen.Game2.Simulation.GameSystems.Player.GameModeObjectBuilder", {})
builder["CreativeGlobal"] = mode == "Creative"
network = cfg.setdefault("Network", {})
if server_name.strip():
    network["SessionName"] = server_name.strip()
else:
    network.setdefault("SessionName", "SE2 Online Server")
network["Password"] = server_password
network["VanillaRespawnShips"] = vanilla_ships.lower() in ("1", "true", "on")
network["Progression"] = block_progression.lower() in ("1", "true", "on")
directory = os.path.dirname(os.path.abspath(path))
fd, tmp = tempfile.mkstemp(prefix=".server.json.", dir=directory, text=True)
try:
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        json.dump(cfg, f, indent=2, ensure_ascii=False)
        f.write("\n")
    os.replace(tmp, path)
except BaseException:
    try: os.unlink(tmp)
    except FileNotFoundError: pass
    raise

# Populate the Admin group used by SE2 Online and mirror these IDs into
# access.json, as the plugin reconciles players.json against that list at load.
# Keep snapshots so changing the Pterodactyl variable can undo only our entries.
permissions_dir = os.path.join(directory, "Permissions")
players_path = os.path.join(permissions_dir, "players.json")
access_path = os.path.join(directory, "access.json")
managed_path = os.path.join(permissions_dir, ".pterodactyl-admin-steam-ids.json")
os.makedirs(permissions_dir, exist_ok=True)
try:
    with open(players_path, "r", encoding="utf-8") as f:
        player_file = json.load(f)
except FileNotFoundError:
    player_file = {"Version": 1, "Players": {}, "MirroredAdmins": []}
if not isinstance(player_file, dict):
    raise SystemExit("ERROR: Permissions/players.json must contain a JSON object.")
player_file.setdefault("Version", 1)
player_file.setdefault("Players", {})
player_file.setdefault("MirroredAdmins", [])
if not isinstance(player_file["Players"], dict) or not isinstance(player_file["MirroredAdmins"], list):
    raise SystemExit("ERROR: Permissions/players.json must contain Players (object) and MirroredAdmins (list).")
try:
    with open(managed_path, "r", encoding="utf-8") as f:
        previous_managed = json.load(f)
except FileNotFoundError:
    previous_managed = {}
if not isinstance(previous_managed, dict):
    raise SystemExit("ERROR: the panel admin tracking file is invalid; back it up, then delete Permissions/.pterodactyl-admin-steam-ids.json.")
managed_players = previous_managed.get("Players", {})
managed_access = previous_managed.get("AccessAdmins", {})
if not isinstance(managed_players, dict) or not isinstance(managed_access, dict):
    raise SystemExit("ERROR: the panel admin tracking file is invalid; back it up, then delete Permissions/.pterodactyl-admin-steam-ids.json.")
current = set(admin_ids)
try:
    with open(access_path, "r", encoding="utf-8") as f:
        access_file = json.load(f)
except FileNotFoundError:
    access_file = {"Version": 1, "Admins": [], "Bans": [], "Whitelist": []}
if not isinstance(access_file, dict) or not isinstance(access_file.get("Admins", []), list):
    raise SystemExit("ERROR: access.json must contain Admins as a list.")
access_file.setdefault("Admins", [])
for steam_id, record in managed_players.items():
    if steam_id not in current:
        if player_file["Players"].get(steam_id) == record.get("managed"):
            previous = record.get("previous")
            if previous is None:
                player_file["Players"].pop(steam_id, None)
            else:
                player_file["Players"][steam_id] = previous
for steam_id, record in managed_access.items():
    if steam_id not in current:
        admins = access_file["Admins"]
        index = next((i for i, item in enumerate(admins) if isinstance(item, dict) and str(item.get("SteamId", "")) == steam_id), None)
        if index is not None:
            previous = record.get("previous")
            if previous is None:
                admins.pop(index)
            else:
                admins[index] = previous
next_managed_players = {}
next_managed_access = {}
for steam_id in admin_ids:
    previous_record = managed_players.get(steam_id)
    previous = previous_record.get("previous") if previous_record is not None else player_file["Players"].get(steam_id)
    existing = player_file["Players"].get(steam_id)
    if not isinstance(existing, dict):
        existing = {}
    assignment = dict(existing)
    assignment["Group"] = "Admin"
    assignment.setdefault("Name", "")
    player_file["Players"][steam_id] = assignment
    next_managed_players[steam_id] = {"previous": previous, "managed": assignment}
    admins = access_file["Admins"]
    access_index = next((i for i, item in enumerate(admins) if isinstance(item, dict) and str(item.get("SteamId", "")) == steam_id), None)
    previous_access_record = managed_access.get(steam_id)
    if previous_access_record is not None:
        # The game may fill in a real player name after first launch; keep managing
        # membership by SteamID while retaining the original entry for removal.
        if access_index is None:
            admins.append(previous_access_record["managed"])
        next_managed_access[steam_id] = previous_access_record
    elif access_index is None:
        access_entry = {"SteamId": int(steam_id), "Name": ""}
        admins.append(access_entry)
        next_managed_access[steam_id] = {"previous": None, "managed": access_entry}
def atomic_json(target, data):
    fd, tmp = tempfile.mkstemp(prefix="." + os.path.basename(target) + ".", dir=os.path.dirname(target), text=True)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(data, f, indent=2, ensure_ascii=False)
            f.write("\n")
        os.replace(tmp, target)
    except BaseException:
        try: os.unlink(tmp)
        except FileNotFoundError: pass
        raise
atomic_json(players_path, player_file)
atomic_json(access_path, access_file)
atomic_json(managed_path, {"Version": 1, "Players": next_managed_players, "AccessAdmins": next_managed_access})
print(f"SE2 global mode: {mode}.")
print(f"Server name: {network['SessionName']} ({'panel variable' if server_name.strip() else 'server.json'}).")
print(f"Join password: {'set' if server_password else 'none'}.")
print(f"Admins configured in Permissions/players.json (Admin group): {len(admin_ids)}.")
print(f"Game worker threads: {'automatic' if worker_threads == 0 else worker_threads}.")
print(f"Tick catch-up: {catch_up_ms} ms.")
if start_content:
    print(f"Start scenario for a new world: {start_content}.")
else:
    print("No forced scenario; resuming the world from SaveId/WorldName if it exists.")
print(f"Vanilla respawn ships: {'enabled' if network['VanillaRespawnShips'] else 'disabled'}.")
print(f"SE2 Online block progression: {'enabled (blocks must be unlocked)' if network['Progression'] else 'disabled (all blocks available)'}.")
PY

if ! command -v Xvfb >/dev/null 2>&1; then echo "ERROR: Xvfb is missing from the Linux image."; exit 2; fi
Xvfb :99 -screen 0 1024x768x24 -nolisten tcp -ac >/dev/null 2>&1 &
XVFB_PID=$!
trap 'kill "$XVFB_PID" 2>/dev/null || true; steam_script_cleanup; steamcmd_sync_home' EXIT
sleep 1
if ! kill -0 "$XVFB_PID" 2>/dev/null; then echo "ERROR: Pulsar's virtual X server did not start."; exit 2; fi
export DISPLAY=:99
export SDL_VIDEODRIVER=offscreen
export SE2_CPU_RENDERING=1
export DOTNET_ROOT="${DOTNET_ROOT:-$ROOT/dotnet}"
export DOTNET_ROOT_X64="$DOTNET_ROOT"
export DOTNET_MULTILEVEL_LOOKUP=0
mkdir -p "$HOME" "$PULSAR_DIR/Modern/Sources" "$PULSAR_DIR/Modern/Profiles"

# LinuxCompat is compiled from source during Pulsar startup. Five minutes
# avoids the default 30-second timeout on this large plugin without requiring
# a manual edit of Pulsar's per-server config.xml.
PULSAR_CONFIG_XML="$PULSAR_DIR/Modern/config.xml"
if [[ ! -f "$PULSAR_CONFIG_XML" ]]; then
  cat > "$PULSAR_CONFIG_XML" <<'EOF'
<?xml version="1.0" encoding="utf-8"?>
<CoreConfig><CompilerTimeout>300000</CompilerTimeout></CoreConfig>
EOF
elif grep -Eq '<CompilerTimeout>[[:space:]]*[0-9]+[[:space:]]*</CompilerTimeout>' "$PULSAR_CONFIG_XML"; then
  sed -E -i 's#<CompilerTimeout>[[:space:]]*[0-9]+[[:space:]]*</CompilerTimeout>#<CompilerTimeout>300000</CompilerTimeout>#' "$PULSAR_CONFIG_XML"
elif grep -q '<CoreConfig[[:space:]>]' "$PULSAR_CONFIG_XML"; then
  sed -i '/<CoreConfig[[:space:]>]/a\  <CompilerTimeout>300000</CompilerTimeout>' "$PULSAR_CONFIG_XML"
else
  echo "ERROR: unexpected format in $PULSAR_CONFIG_XML; CompilerTimeout not set."
  exit 2
fi
echo "Pulsar/LinuxCompat compile timeout set to 300000 ms (5 minutes)."

# Seed only missing config files. Use root-relative plugin folder so uploads can be relocated.
if [[ ! -f "$PULSAR_DIR/Modern/Sources/sources.xml" ]]; then
cat > "$PULSAR_DIR/Modern/Sources/sources.xml" <<EOF
<?xml version="1.0"?>
<SourcesConfig><ShowWarning>false</ShowWarning><MaxSourceAge>2</MaxSourceAge><LocalHubSources/><RemoteHubSources/><RemotePluginSources/><LocalPluginSources><LocalPlugin><Name>SE2 Online Linux headless</Name><Folder>$ROOT/Y51_SE2Online</Folder><File>Y51_SE2Online.xml</File><Enabled>true</Enabled></LocalPlugin></LocalPluginSources><ModSources/></SourcesConfig>
EOF
fi
if [[ ! -f "$PULSAR_DIR/Modern/Profiles/Current.xml" ]]; then
cat > "$PULSAR_DIR/Modern/Profiles/Current.xml" <<'EOF'
<?xml version="1.0"?>
<Profile><Name>Current</Name><GitHub/><DevFolder><LocalFolderConfig><Id>5EA5AFEC-6B23-44C1-91C4-A5FB5A68090B</Id><DebugBuild>false</DebugBuild></LocalFolderConfig></DevFolder><Local/><Mods/></Profile>
EOF
fi
cd "$PULSAR_DIR"
echo "Experimental SE2Online native Linux headless; config=$CONFIG"

# SE2 Online writes its server messages to dedicated-console.jsonl, not to the
# console. Mirror them into the console so the panel sees the "ready" line
# ("dedicated: configuration loaded from") and switches the server to Running.
CONSOLE_JSONL="$(dirname "$CONFIG")/dedicated-console.jsonl"
python3 -u - "$CONSOLE_JSONL" <<'PY' &
import json, os, sys, time
path = sys.argv[1]
existed = os.path.exists(path)
f = None; ino = None; buf = ""
def open_log(from_end):
    global f, ino, buf
    if f: f.close()
    f = open(path, "r", encoding="utf-8", errors="replace")
    if from_end: f.seek(0, 2)
    ino = os.fstat(f.fileno()).st_ino; buf = ""
while True:
    if f is None:
        if os.path.exists(path):
            open_log(existed)   # old file: only new lines; new file: from the start
        else:
            time.sleep(0.5); continue
    line = f.readline()
    if line:
        buf += line
        if not buf.endswith("\n"): continue
        line, buf = buf, ""
        try:
            e = json.loads(line)
            print(f"[{e.get('Level', '')}] {e.get('Message', '')}", flush=True)
        except Exception:
            print(line.rstrip(), flush=True)
        continue
    time.sleep(0.5)
    try:
        st = os.stat(path)
        if st.st_ino != ino or st.st_size < f.tell():
            open_log(False)     # file was replaced or truncated
    except FileNotFoundError:
        pass
PY
LOG_MIRROR_PID=$!
trap 'kill "$LOG_MIRROR_PID" 2>/dev/null || true; kill "$XVFB_PID" 2>/dev/null || true; steam_script_cleanup; steamcmd_sync_home' EXIT

STOP_MARKER="$ROOT/.stop-requested"
rm -f -- "$STOP_MARKER"
exec 3<&0
"$PULSAR_BIN" -noUpdate -sources -noPrompt -noSplash -lazySteam -noDiscord -noStats -multiInstance -game2 "$GAME2_DIR" \
  -allowMultiple -localDedicatedServer -y51headless "-y51dedicated:$CONFIG" </dev/null 3<&- &
PULSAR_PID=$!

# Wings writes the egg stop command to stdin. Keep that input on the wrapper, not Pulsar,
# and translate it to Y51's command file so its final-save path runs before the process exits.
forward_panel_commands() {
  local command
  while IFS= read -r command; do
    case "${command,,}" in
      stop|"stop now")
        printf 'stop now\n' > "$ROOT/dedicated-command.txt"
        : > "$STOP_MARKER"
        echo "Pterodactyl stop forwarded to Y51; waiting for the final world save."
        ;;
      *)
        echo "Console input ignored by the headless runner; use RCON for administration."
        ;;
    esac
  done
}
forward_panel_commands <&3 &
INPUT_PID=$!

set +e
wait "$PULSAR_PID" 2>/dev/null
EXIT_CODE=$?
kill "$INPUT_PID" 2>/dev/null || true
wait "$INPUT_PID" 2>/dev/null || true
sleep 1   # let the last log lines reach the console
kill "$LOG_MIRROR_PID" 2>/dev/null || true
# Pulsar ends the game with SIGKILL after a normal shutdown (by design), which
# shows up as exit code 137. After a panel stop that is a clean exit.
if [[ "$EXIT_CODE" -eq 137 && -e "$STOP_MARKER" ]]; then
  echo "Server stopped normally (Pulsar ends the game process with SIGKILL after saving)."
  EXIT_CODE=0
fi
rm -f -- "$STOP_MARKER"
exec 3<&-
exit "$EXIT_CODE"
}
