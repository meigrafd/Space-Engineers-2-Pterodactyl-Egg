#!/usr/bin/env bash
# update-se2online-plugin.sh
# Updates the SE2 Online plugin of a Linux (Pulsar/LinuxCompat) SE2 server to the
# newest upstream version from github.com/yellow5111/SE2Online and re-applies the
# Linux headless changes of the Space-Engineers-2-Pterodactyl-Egg.
#
# Run it on the Docker host (as root) with the server STOPPED:
#   bash update-se2online-plugin.sh /path/to/server/volume          # update to latest
#   bash update-se2online-plugin.sh /path/to/server/volume <commit>  # specific commit
# Options: -y (no confirmation), -f (also when versions are equal / new components)
# Needs: curl, tar, patch, sha256sum
{
set -Eeuo pipefail

UPSTREAM="yellow5111/SE2Online"
GENERATOR_SHA="379c2109e35d660709feb5f45fec19ba5df36e462f8ade75790ef828fa3b224f"
# Component classes the Linux headless metadata registration was checked against.
KNOWN_COMPONENTS="HeadlessParallelInitComponent NametagMarkerProvider PingMarkerProvider ServerParallelInitComponent WorldSocialSaveComponent"

YES=0; FORCE=0; ARGS=()
for a in "$@"; do
  case "$a" in
    -y) YES=1 ;;
    -f) FORCE=1 ;;
    -h|--help) sed -n '2,13p' "$0"; exit 0 ;;
    *) ARGS+=("$a") ;;
  esac
done
SERVER_DIR="${ARGS[0]:-}"
REF="${ARGS[1]:-main}"
die() { echo "ERROR: $*" >&2; exit 1; }

[[ -n "$SERVER_DIR" ]] || die "usage: $0 [-y] [-f] <server volume dir> [commit]"
PLUGIN="$SERVER_DIR/Y51_SE2Online"
[[ -f "$PLUGIN/Y51_SE2Online.xml" ]] || die "$PLUGIN/Y51_SE2Online.xml not found - is this the right server folder?"
for t in curl tar patch sha256sum; do
  command -v "$t" >/dev/null || die "'$t' missing (Debian: apt install $t)"
done
if command -v pgrep >/dev/null && pgrep -f -- "-y51dedicated:" >/dev/null; then
  echo "WARNING: an SE2 Online server process is running on this machine."
  echo "         Make sure THIS server is stopped before continuing."
fi

version_of() { sed -n 's/.*Version = "\([0-9.]*\)".*/\1/p' "$1/CurrentBundle.cs" 2>/dev/null | head -1; }
OLD_VERSION="$(version_of "$PLUGIN")"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
echo "Downloading $UPSTREAM ($REF) ..."
curl -fsSL --retry 3 "https://github.com/$UPSTREAM/archive/$REF.tar.gz" -o "$TMP/src.tgz" \
  || die "download failed"
mkdir "$TMP/src"
tar -xzf "$TMP/src.tgz" -C "$TMP/src"
SRC="$(dirname "$(find "$TMP/src" -mindepth 3 -maxdepth 3 -path '*/Y51_SE2Online/CurrentBundle.cs' -print -quit)")"
[[ -f "$SRC/CurrentBundle.cs" ]] || die "unexpected archive layout (no Y51_SE2Online/CurrentBundle.cs)"
ROOT_SRC="$(dirname "$SRC")"
NEW_VERSION="$(version_of "$SRC")"
echo "Installed: ${OLD_VERSION:-unknown}   Upstream: ${NEW_VERSION:-unknown}"
if [[ "$OLD_VERSION" == "$NEW_VERSION" && "$FORCE" -eq 0 ]]; then
  echo "Already up to date. Use -f to reinstall anyway."; exit 0
fi

# New engine components would also need to be registered in the Linux headless
# metadata (MpPlugin.RegisterHeadlessMetadata). Stop if upstream added some.
FOUND="$(grep -rhoE 'class [A-Za-z0-9_]+[[:space:]]*(\([^)]*\))?[[:space:]]*:[[:space:]]*(Component|CoreSceneComponent|SessionComponent|EngineComponent)\b' \
  --include='*.cs' "$SRC/Y51_SE2Online" | awk '{print $2}' | sort -u | tr '\n' ' ')"
NEWCOMP=""
for c in $FOUND; do [[ " $KNOWN_COMPONENTS " == *" $c "* ]] || NEWCOMP+="$c "; done
if [[ -n "$NEWCOMP" ]]; then
  echo "WARNING: upstream has new engine components: $NEWCOMP"
  echo "         The Linux headless patch may need to register them, or worlds may fail to load."
  [[ "$FORCE" -eq 1 ]] || die "stopping. Re-run with -f to try anyway (keep the backup!)."
fi

# Build the new plugin folder in a staging area.
STAGE="$TMP/Y51_SE2Online"
cp -a "$SRC" "$STAGE"
cat > "$TMP/linux.patch" <<'__SE2_LINUX_PATCH_END__'
diff -ruN a/Y51_SE2Online/Dedicated/DedicatedConfig.cs b/Y51_SE2Online/Dedicated/DedicatedConfig.cs
--- a/Y51_SE2Online/Dedicated/DedicatedConfig.cs	2026-12-07 23:44:12.425745000 +0100
+++ b/Y51_SE2Online/Dedicated/DedicatedConfig.cs	2026-12-07 23:44:14.558018800 +0100
@@ -24,6 +24,8 @@
     public bool? PlayMission { get; set; }
     public int SaveIntervalSeconds { get; set; } = 300;
     public bool SaveOnExit { get; set; } = true;
+    /// <summary>When a moving ship docks to a static grid, move items from its cargo containers/connectors into cargo containers on the static grid.</summary>
+    public bool AutoUnloadDockedShips { get; set; }
     /// <summary>Seconds of chat warnings before a stop while players are online; 0 stops at once.</summary>
     public int ShutdownCountdownSeconds { get; set; } = 60;
     [JsonObjectCreationHandling(JsonObjectCreationHandling.Populate)]
diff -ruN a/Y51_SE2Online/Dedicated/DockUnload.cs b/Y51_SE2Online/Dedicated/DockUnload.cs
--- a/Y51_SE2Online/Dedicated/DockUnload.cs	1970-01-01 01:00:00.000000000 +0100
+++ b/Y51_SE2Online/Dedicated/DockUnload.cs	2026-12-07 23:44:14.566875700 +0100
@@ -0,0 +1,342 @@
+using System;
+using System.Collections.Generic;
+using System.Linq;
+using Keen.Game2.Simulation.WorldObjects.CubeBlocks;
+using Keen.Game2.Simulation.WorldObjects.CubeBlocks.MechanicalBlocks;
+using Keen.Game2.Simulation.WorldObjects.CubeGrids;
+using Keen.Game2.Simulation.WorldObjects.CubeGrids.ResourceDistribution.Conveyors;
+using Keen.Game2.Simulation.WorldObjects.Items;
+using Keen.VRage.Core;
+using Keen.VRage.Core.Game.Components;
+using Keen.VRage.Core.Game.Data;
+using Keen.VRage.Core.Game.Systems;
+using Keen.VRage.DCS.Components;
+using Keen.VRage.Library.Mathematics;
+using Y51_SE2Online.Core;
+
+namespace Y51_SE2Online.Dedicated;
+
+/// <summary>
+/// Dedicated-server workaround for connector inventory transfer. Exactly one connected connector must have Eject Items
+/// enabled; that connector's grid is the source and the other grid is the destination. Transfers stay within the conveyor
+/// network reachable from each connector. When a connector is undocked with Eject Items off, its contents are returned to
+/// the nearest reachable cargo container on its own grid. No game conveyor/ejection system is patched.
+/// </summary>
+internal static class DockUnload
+{
+    private const long ScanIntervalMs = 2000;
+    private const long DiagnosticLogIntervalMs = 15000;
+    private const long ScanSummaryIntervalMs = 60000;
+    private static long _nextScanMs;
+    private static long _lastInactiveLogMs;
+    private static long _lastScanSummaryMs;
+    private static readonly Dictionary<string, long> LoggedPairs = new(StringComparer.Ordinal);
+    private static readonly Dictionary<string, long> LoggedPairPlans = new(StringComparer.Ordinal);
+    private static readonly Dictionary<string, long> LoggedInventoryMoves = new(StringComparer.Ordinal);
+
+    public static void Tick(Session session)
+    {
+        long now = Environment.TickCount64;
+        if (!DedicatedRuntime.Requested) return;
+        if (DedicatedRuntime.Config?.AutoUnloadDockedShips != true)
+        {
+            if (now - _lastInactiveLogMs >= 60000)
+            {
+                _lastInactiveLogMs = now;
+                GameLog.Instance.Info("dedicated: connector auto-transfer inactive; AutoUnloadDockedShips is false or missing in the loaded server configuration");
+            }
+            return;
+        }
+        if (now < _nextScanMs) return;
+        _nextScanMs = now + ScanIntervalMs;
+
+        try { Scan(session); }
+        catch (Exception ex) { GameLog.Instance.WarnOnce("dedicated-dock-unload", "dedicated: dock auto-unload scan failed; automatic unloading is paused for this scan: " + ex); }
+    }
+
+    private static void Scan(Session session)
+    {
+        var handledConnectedPairs = new HashSet<string>(StringComparer.Ordinal);
+        var handledUndockedConnectors = new HashSet<string>(StringComparer.Ordinal);
+        int connectorsSeen = 0;
+        int connectedConnectorsSeen = 0;
+        foreach (Entity grid in session.GetEntitiesOfType<CubeGridComponent>())
+        {
+            var cube = grid.TryGet<CubeGridComponent>();
+            if (cube == null) continue;
+
+            cube.VisitAllBlocksWithComponent((CubeBlockComponent block) =>
+            {
+                var connector = block.Entity.TryGet<ConnectorComponent>();
+                if (connector == null) return;
+                connectorsSeen++;
+                var localEjector = block.Entity.TryGet<ItemEjectorComponent>();
+                if (connector.IsConnected && connector.ConnectedEntity is { } remoteConnector)
+                {
+                    connectedConnectorsSeen++;
+                    string first = block.Entity.ToString();
+                    string second = remoteConnector.ToString();
+                    string pairKey = string.CompareOrdinal(first, second) < 0 ? first + "|" + second : second + "|" + first;
+                    if (handledConnectedPairs.Add(pairKey))
+                        ProcessConnectedPair(block.Entity, localEjector, remoteConnector);
+                    return;
+                }
+
+                // Items can remain in the connector inventory after it is undocked. Return them locally only when the
+                // connector is not configured to eject into the world; inaccessible or full cargo stays in place to retry.
+                if (localEjector?.IsEnabled == false && handledUndockedConnectors.Add(block.Entity.ToString()) &&
+                    block.Entity.TryGet<CubeBlockComponent>()?.Grid is { } owningGrid)
+                    ReturnUndockedConnectorItems(owningGrid, block.Entity);
+            });
+        }
+
+        long now = Environment.TickCount64;
+        if (now - _lastScanSummaryMs >= ScanSummaryIntervalMs)
+        {
+            _lastScanSummaryMs = now;
+            GameLog.Instance.Info($"dedicated: connector auto-transfer scan active; connector blocks seen={connectorsSeen}, connected endpoints seen={connectedConnectorsSeen}, unique connected pairs={handledConnectedPairs.Count}");
+        }
+    }
+
+    private static void ProcessConnectedPair(Entity localConnector, ItemEjectorComponent localEjector, Entity remoteConnector)
+    {
+        // Process each locked pair once. The eject setting selects direction; equal settings mean no transfer.
+        if (string.CompareOrdinal(localConnector.ToString(), remoteConnector.ToString()) >= 0) return;
+        var remoteEjector = remoteConnector.TryGet<ItemEjectorComponent>();
+        if (localEjector == null || remoteEjector == null) return;
+
+        string pairKey = $"{localConnector}|{remoteConnector}";
+        string stateKey = $"{pairKey}|{localEjector.IsEnabled}|{remoteEjector.IsEnabled}";
+        if (ShouldLog(LoggedPairPlans, stateKey, Environment.TickCount64))
+            GameLog.Instance.Info($"dedicated: connector pair state: local {localConnector} eject={localEjector.IsEnabled}; remote {remoteConnector} eject={remoteEjector.IsEnabled}; {(localEjector.IsEnabled == remoteEjector.IsEnabled ? "transfer disabled (both settings match)" : "transfer direction follows the connector set to eject")}");
+        if (localEjector.IsEnabled == remoteEjector.IsEnabled) return;
+
+        var localBlock = localConnector.TryGet<CubeBlockComponent>();
+        var remoteBlock = remoteConnector.TryGet<CubeBlockComponent>();
+        Entity localGrid = localBlock?.Grid?.Entity;
+        Entity remoteGrid = remoteBlock?.Grid?.Entity;
+        if (localGrid == null || remoteGrid == null || remoteGrid == localGrid) return;
+
+        Entity sourceGrid = localEjector.IsEnabled ? localGrid : remoteGrid;
+        Entity targetGrid = localEjector.IsEnabled ? remoteGrid : localGrid;
+        Entity sourceConnector = localEjector.IsEnabled ? localConnector : remoteConnector;
+        Entity targetConnector = localEjector.IsEnabled ? remoteConnector : localConnector;
+        string plan = $"{stateKey}|{localGrid}|{remoteGrid}";
+        if (ShouldLog(LoggedPairPlans, plan, Environment.TickCount64))
+            GameLog.Instance.Info($"dedicated: connector transfer plan: local {localConnector} eject={localEjector.IsEnabled} grid={localGrid}; remote {remoteConnector} eject={remoteEjector.IsEnabled} grid={remoteGrid}; source {sourceConnector} grid={sourceGrid}; destination {targetConnector} grid={targetGrid}");
+        var sourceCube = sourceGrid.TryGet<CubeGridComponent>();
+        var targetCube = targetGrid.TryGet<CubeGridComponent>();
+        if (sourceCube == null || targetCube == null) return;
+        var sourceAnchor = ConnectorInventory(sourceConnector);
+        var targetAnchor = ConnectorInventory(targetConnector);
+        if (sourceAnchor == null || targetAnchor == null) return;
+
+        // Keep the known-working cargo/cockpit/connector inventory selection. On a base side, restrict the
+        // transfer endpoints to cargo containers; on a vessel side, also include cockpit and storage blocks.
+        bool sourceIsVessel = HasCockpit(sourceCube);
+        bool targetIsVessel = HasCockpit(targetCube);
+        var sourceCandidates = TransferInventories(sourceCube, sourceConnector, sourceIsVessel);
+        var targetCandidates = TransferInventories(targetCube, targetConnector, targetIsVessel);
+        if (sourceCandidates.Count == 0 || targetCandidates.Count == 0) return;
+
+        int loaded = TransferIntoConnector(sourceCandidates, sourceAnchor);
+        int crossed = TransferConnectorToConnector(sourceAnchor, targetAnchor);
+        int unloaded = TransferOutOfConnector(targetAnchor, targetCandidates);
+        string routeKey = $"{sourceConnector}->{targetConnector}|{sourceGrid}->{targetGrid}";
+        if (ShouldLog(LoggedPairs, routeKey, Environment.TickCount64))
+            GameLog.Instance.Info($"dedicated: connector route {sourceGrid} storage->connector {sourceConnector}: {loaded} stacks; connector {sourceConnector}->{targetConnector}: {crossed} stacks; connector {targetConnector}->storage {targetGrid}: {unloaded} stacks; candidate inventories source={sourceCandidates.Count} destination={targetCandidates.Count}; source conveyor={(sourceAnchor.ConveyorSystem != null)} destination conveyor={(targetAnchor.ConveyorSystem != null)}");
+    }
+
+    private static int TransferIntoConnector(List<InventoryComponent> sourceCandidates, InventoryComponent sourceAnchor)
+    {
+        int movedStacks = 0;
+        var reachableByItem = new Dictionary<ItemDefinition, HashSet<InventoryComponent>>();
+        foreach (var source in sourceCandidates)
+        {
+            if (source == sourceAnchor) continue;
+            foreach (var stack in source.Items.ToArray())
+            {
+                if (!reachableByItem.TryGetValue(stack.Definition, out var reachable))
+                {
+                    reachable = new HashSet<InventoryComponent>(ReachableInventories(sourceAnchor, stack.Definition));
+                    reachableByItem.Add(stack.Definition, reachable);
+                }
+                if (!reachable.Contains(source)) continue;
+                FixedPoint amount = source.TransferByDef(sourceAnchor, stack.Definition, null, stack.Amount, allowPartial: true);
+                if (amount > FixedPoint.Zero)
+                {
+                    movedStacks++;
+                    LogInventoryMove("storage-to-connector", source, sourceAnchor, stack.Definition, amount);
+                }
+            }
+        }
+        return movedStacks;
+    }
+
+    private static int TransferConnectorToConnector(InventoryComponent sourceAnchor, InventoryComponent targetAnchor)
+    {
+        int movedStacks = 0;
+        foreach (var stack in sourceAnchor.Items.ToArray())
+        {
+            FixedPoint amount = sourceAnchor.TransferByDef(targetAnchor, stack.Definition, null, stack.Amount, allowPartial: true);
+            if (amount > FixedPoint.Zero)
+            {
+                movedStacks++;
+                LogInventoryMove("connector-to-connector", sourceAnchor, targetAnchor, stack.Definition, amount);
+            }
+        }
+        return movedStacks;
+    }
+
+    private static int TransferOutOfConnector(InventoryComponent targetAnchor, List<InventoryComponent> targetCandidates)
+    {
+        int movedStacks = 0;
+        var reachableByItem = new Dictionary<ItemDefinition, HashSet<InventoryComponent>>();
+        foreach (var stack in targetAnchor.Items.ToArray())
+        {
+            if (!reachableByItem.TryGetValue(stack.Definition, out var reachable))
+            {
+                reachable = new HashSet<InventoryComponent>(ReachableInventories(targetAnchor, stack.Definition));
+                reachableByItem.Add(stack.Definition, reachable);
+            }
+            FixedPoint remaining = stack.Amount;
+            foreach (var target in targetCandidates)
+            {
+                if (target == targetAnchor || !reachable.Contains(target) || remaining <= FixedPoint.Zero) continue;
+                FixedPoint amount = targetAnchor.TransferByDef(target, stack.Definition, null, remaining, allowPartial: true);
+                if (amount > FixedPoint.Zero)
+                {
+                    remaining -= amount;
+                    LogInventoryMove("connector-to-storage", targetAnchor, target, stack.Definition, amount);
+                }
+            }
+            if (remaining < stack.Amount) movedStacks++;
+        }
+        return movedStacks;
+    }
+
+    private static void ReturnUndockedConnectorItems(CubeGridComponent cube, Entity connectorEntity)
+    {
+        var connectorInventory = ConnectorInventory(connectorEntity);
+        if (connectorInventory == null || !connectorInventory.HasAnyItem()) return;
+        var localCargo = CargoInventories(cube, excludedConnector: connectorEntity);
+        if (localCargo.Count == 0) return;
+
+        int movedStacks = 0;
+        foreach (var stack in connectorInventory.Items.ToArray())
+        {
+            var reachable = ReachableInventories(connectorInventory, stack.Definition);
+            var connectorBlock = connectorEntity.TryGet<CubeBlockComponent>();
+            if (connectorBlock == null) return;
+            var at = connectorBlock.Data.GetWorldTransform().Position;
+            var nearestFirst = localCargo
+                .Where(reachable.Contains)
+                .OrderBy(inv => Vector3D.DistanceSquared(BlockPosition(inv), at));
+            FixedPoint remaining = stack.Amount;
+            foreach (var target in nearestFirst)
+            {
+                if (remaining <= FixedPoint.Zero) break;
+                FixedPoint amount = connectorInventory.TransferByDef(target, stack.Definition, null, remaining, allowPartial: true);
+                if (amount > FixedPoint.Zero) remaining -= amount;
+            }
+            if (remaining < stack.Amount) movedStacks++;
+        }
+
+        if (movedStacks > 0)
+        {
+            string key = "undocked:" + connectorEntity;
+            if (ShouldLog(LoggedPairs, key, Environment.TickCount64))
+                GameLog.Instance.Info($"dedicated: returned {movedStacks} item stacks from undocked connector {connectorEntity} to the nearest reachable cargo containers; any remainder stays in the connector and will be retried");
+        }
+    }
+
+    private static List<InventoryComponent> ReachableInventories(InventoryComponent anchor, ItemDefinition item)
+    {
+        var result = new List<InventoryComponent>();
+        if (anchor == null) return result;
+        // The game's iterator may return only inventories reached through graph edges, omitting the starting
+        // connector inventory itself. Include that endpoint so items already inside a connector can transfer too.
+        result.Add(anchor);
+        if (anchor.ConveyorSystem == null) return result;
+        foreach (var inventory in ConveyorSystemComponent.IterateReachableInventories(anchor, item, followEdgeDirection: false, mustContainTheItem: false))
+            if (inventory != null && !result.Contains(inventory)) result.Add(inventory);
+        return result;
+    }
+
+    private static Vector3D BlockPosition(InventoryComponent inventory)
+    {
+        var block = inventory?.Entity.TryGet<CubeBlockComponent>();
+        return block?.Data.GetWorldTransform().Position ?? default;
+    }
+
+    private static InventoryComponent ConnectorInventory(Entity connector) =>
+        connector?.Components.OfType<InventoryComponent>().FirstOrDefault();
+
+    private static bool ShouldLog(Dictionary<string, long> lastLogged, string key, long now)
+    {
+        if (lastLogged.TryGetValue(key, out long previous) && now - previous < DiagnosticLogIntervalMs) return false;
+        lastLogged[key] = now;
+        return true;
+    }
+
+    private static void LogInventoryMove(string stage, InventoryComponent source, InventoryComponent target,
+        ItemDefinition item, FixedPoint amount)
+    {
+        string key = $"{stage}|{source?.Entity}|{target?.Entity}|{item}";
+        if (ShouldLog(LoggedInventoryMoves, key, Environment.TickCount64))
+            GameLog.Instance.Info($"dedicated: connector transfer detail stage={stage}; item={item}; amount={amount}; source inventory={source?.Entity}; destination inventory={target?.Entity}");
+    }
+
+    private static List<InventoryComponent> TransferInventories(CubeGridComponent cube, Entity connector, bool vessel)
+    {
+        if (!vessel)
+            return CargoInventories(cube);
+
+        var result = CargoInventories(cube, includedConnector: connector, includeCockpits: true);
+        // Include other named storage blocks without treating every machine inventory as a transfer endpoint.
+        cube.VisitAllBlocksWithComponent((CubeBlockComponent block) =>
+        {
+            if (block.Grid?.Entity != cube.Entity) return;
+            string name = block.Entity.GetComposition()?.DebugNameShort ?? "";
+            bool storage = name.Contains("Storage", StringComparison.OrdinalIgnoreCase) ||
+                           name.Contains("Container", StringComparison.OrdinalIgnoreCase) ||
+                           name.Contains("Cargo", StringComparison.OrdinalIgnoreCase);
+            if (storage) result.AddRange(block.Entity.Components.OfType<InventoryComponent>());
+        });
+        // Composite-grid traversal can omit a connector block; include its own inventory on vessel sides.
+        var connectorInventory = ConnectorInventory(connector);
+        if (connectorInventory != null && !result.Contains(connectorInventory)) result.Add(connectorInventory);
+        return result.Distinct().ToList();
+    }
+
+    private static bool HasCockpit(CubeGridComponent cube)
+    {
+        bool found = false;
+        cube.VisitAllBlocksWithComponent((CubeBlockComponent block) =>
+        {
+            if (block.Grid?.Entity != cube.Entity) return;
+            if (block.Entity.TryGet<CockpitComponent>() != null) found = true;
+        });
+        return found;
+    }
+
+    private static List<InventoryComponent> CargoInventories(CubeGridComponent cube, Entity includedConnector = null,
+        Entity excludedConnector = null, bool includeCockpits = false)
+    {
+        var result = new List<InventoryComponent>();
+        cube.VisitAllBlocksWithComponent((CubeBlockComponent block) =>
+        {
+            // VisitAllBlocksWithComponent can traverse a docked composite. Do not let inventories
+            // from the opposite grid become local candidates, or transferred cargo loops back.
+            if (block.Grid?.Entity != cube.Entity) return;
+            string name = block.Entity.GetComposition()?.DebugNameShort ?? "";
+            bool cargo = name.Contains("CargoContainer", StringComparison.OrdinalIgnoreCase);
+            bool connector = includedConnector != null && block.Entity == includedConnector;
+            bool cockpit = includeCockpits && block.Entity.TryGet<CockpitComponent>() != null;
+            if (excludedConnector != null && block.Entity == excludedConnector) return;
+            if (!cargo && !connector && !cockpit) return;
+            result.AddRange(block.Entity.Components.OfType<InventoryComponent>());
+        });
+        return result.Distinct().ToList();
+    }
+}
diff -ruN a/Y51_SE2Online/Dedicated/HeadlessEngine.cs b/Y51_SE2Online/Dedicated/HeadlessEngine.cs
--- a/Y51_SE2Online/Dedicated/HeadlessEngine.cs	2026-12-07 23:44:12.440144000 +0100
+++ b/Y51_SE2Online/Dedicated/HeadlessEngine.cs	2026-12-07 23:44:22.163232500 +0100
@@ -177,18 +177,7 @@
         Add(engine, "Game2.Simulation", "Keen.Game2.Simulation.GameSystems.Physicss.DefaultPhysicsSettingsComponent");
         Extend(engine, "VRage.Physics", "Keen.VRage.Physics.Extensions.EngineBuilderExtensions", "AddPhysicsServer", (object)null);
         Extend(engine, "VRage.AI", "Keen.VRage.AI.Extensions.EngineBuilderExtensions", "AddAI");
-        if (OperatingSystem.IsLinux())
-        {
-            // LinuxCompat (loaded by the Linux runner) replaces the Win32 platform; WinPlatform only holds Windows profile optimization.
-            Add(engine, "LinuxCompat", "ClientPlugin.Platform.LinuxSystemEngineComponent");
-            Add(engine, "LinuxCompat", "ClientPlugin.Platform.LinuxMemoryEngineComponent");
-        }
-        else
-        {
-            Add(engine, "VRage.Platform.Windows", "Keen.VRage.Platform.Windows.EngineComponents.WinPlatformEngineComponent");
-            Add(engine, "VRage.Platform.Windows", "Keen.VRage.Platform.Windows.EngineComponents.WinSystemEngineComponent");
-            Add(engine, "VRage.Platform.Windows", "Keen.VRage.Platform.Windows.EngineComponents.WinMemoryEngineComponent");
-        }
+        AddHeadlessPlatform(engine);
         engine.Add<WallTimeProviderComponent>(__instance.ApplicationLoop);
         string maxPlayers = args.FirstOrDefault(a => a.StartsWith("-maxPlayers:", StringComparison.Ordinal));
         if (maxPlayers != null && int.TryParse(maxPlayers.Substring("-maxPlayers:".Length), out int max) && max >= 1)
@@ -357,6 +346,33 @@
             || name.EndsWith("GameRenderComponent", StringComparison.Ordinal);
     }
 
+    private static void AddHeadlessPlatform(EngineBuilder engine)
+    {
+        if (OperatingSystem.IsLinux())
+        {
+            // Pulsar compiles local folder plugins into generated assembly names,
+            // so Assembly.Load("LinuxCompat") cannot resolve the loaded plugin.
+            var linuxCompat = AppDomain.CurrentDomain.GetAssemblies()
+                .FirstOrDefault(a => a.GetType("ClientPlugin.Platform.LinuxSystemEngineComponent", false) != null)
+                ?? throw new InvalidOperationException("Pulsar loaded no LinuxCompat platform assembly");
+            Add(engine, linuxCompat, "ClientPlugin.Platform.LinuxSystemEngineComponent");
+            Add(engine, linuxCompat, "ClientPlugin.Platform.LinuxRenderEngineComponent");
+            Add(engine, linuxCompat, "ClientPlugin.Platform.LinuxMemoryEngineComponent");
+            var platformObjectBuilder = Activator.CreateInstance(Resolve("VRage.Core", "Keen.VRage.Core.PlatformObjectBuilder"));
+            var hiddenWindow = platformObjectBuilder.GetType().GetProperty("HiddenWindow");
+            if (hiddenWindow?.CanWrite == true) hiddenWindow.SetValue(platformObjectBuilder, true);
+            Add(engine, linuxCompat, "ClientPlugin.Platform.LinuxWindowsEngineComponent", platformObjectBuilder);
+            GameLog.Instance.Info("dedicated: using LinuxCompat platform components in headless mode");
+            return;
+        }
+
+        Add(engine, "VRage.Platform.Windows", "Keen.VRage.Platform.Windows.EngineComponents.WinPlatformEngineComponent");
+        Add(engine, "VRage.Platform.Windows", "Keen.VRage.Platform.Windows.EngineComponents.WinSystemEngineComponent");
+        Add(engine, "VRage.Platform.Windows", "Keen.VRage.Platform.Windows.EngineComponents.WinMemoryEngineComponent");
+    }
+
+    private static void Add(EngineBuilder engine, Assembly assembly, string name, object objectBuilder = null) =>
+        engine.Add(new EntityBuilder.ComponentBuildInfo { Type = assembly.GetType(name, true), ObjectBuilder = objectBuilder });
     private static Type Resolve(string assembly, string name) => Assembly.Load(assembly).GetType(name, true);
 
     private static void Add(EngineBuilder engine, string assembly, string name) =>
diff -ruN a/Y51_SE2Online/Engine/OwnStories.cs b/Y51_SE2Online/Engine/OwnStories.cs
--- a/Y51_SE2Online/Engine/OwnStories.cs	2026-12-07 23:44:13.183361400 +0100
+++ b/Y51_SE2Online/Engine/OwnStories.cs	2026-12-07 23:44:14.583149500 +0100
@@ -4,6 +4,7 @@
 using System.Linq;
 using System.Reflection;
 using System.Runtime.CompilerServices;
+using Keen.Game2.Simulation.GameSystems.Toolbars;
 using Keen.VRage.Library.Reflection;
 using Keen.VRage.Library.UI;
 using Keen.VRage.Library.Utils;
@@ -12,6 +13,7 @@
 using Keen.VRage.Multiplayer.NetworkStories;
 using Keen.VRage.Multiplayer.Replications;
 using Keen.VRage.Multiplayer.Replications.FailureStrategies;
+using Keen.VRage.Multiplayer.Sessions;
 using Keen.VRage.Multiplayer.Transport;
 using Y51_SE2Online.Core;
 
@@ -57,6 +59,7 @@
 	private static readonly ConcurrentDictionary<Type, Plan> Plans = new();
 
 	public static long ClosuresFilled;
+	public static long ToolbarTilesNormalized;
 
 	private static Plan PlanOf(Type machine) => Plans.GetOrAdd(machine, t => new Plan(t));
 
@@ -71,7 +74,7 @@
 	/// The hop's fields of a story about to move, or null when it cannot cross: a field the other side has no counterpart
 	/// for under a skip strategy (the game drops such a story), or a value no serializer handles.
 	/// </summary>
-	public static OwnStoryMove? Capture(StoryId id, IAsyncStateMachine machine, IReplicationSerializationContext ids, out string? why)
+	public static OwnStoryMove? Capture(StoryId id, IAsyncStateMachine machine, IReplicationSerializationContext ids, bool server, out string? why)
 	{
 		why = null;
 		var plan = PlanOf(machine.GetType());
@@ -85,6 +88,11 @@
 		foreach (var field in fields)
 		{
 			object? value = field.GetValue(machine);
+			if (!server && IsPlayerToolbarSetTile(machine) && field.Name == "tile" && value is ReleaseToServer<ToolbarTile> release)
+			{
+				ToolbarTile normalized = ExpandModdedToolbarTile(release.Value);
+				if (!ReferenceEquals(normalized, release.Value)) value = new ReleaseToServer<ToolbarTile>(normalized);
+			}
 			if (IsUnpairedSkip(field.FieldType, value, ids) || ObservableObjectReplicationDeltas.ContainsUnpairedReplicatedReference(value, ids))
 			{
 				why = field.Name + " names something the other side does not have";
@@ -100,6 +108,36 @@
 		return move;
 	}
 
+	/// <summary>
+	/// A headless server can have a mod's block definitions without its client-only BlockGroupDefinition. A personal
+	/// toolbar request normally sends that category definition inside BlockGroupToolbarTile, so the server rejects the
+	/// whole RequestSetTile story before its handler runs. Send the same choices as a supported explicit list tile.
+	/// </summary>
+	private static bool IsPlayerToolbarSetTile(IAsyncStateMachine machine)
+		=> machine.GetType().DeclaringType == typeof(PlayerToolbarServerSessionComponent)
+			&& machine.GetType().Name.StartsWith("<RequestSetTile>", StringComparison.Ordinal);
+
+	private static ToolbarTile ExpandModdedToolbarTile(ToolbarTile tile)
+	{
+		IEnumerable<Keen.VRage.DCS.Definitions.EntityCompositeDefinition>? blocks = tile switch
+		{
+			BlockGroupToolbarTile group => group.GetAllBlocks(),
+			BlockKindToolbarTile kind when kind.BlockKind != null => kind.BlockKind.Blocks,
+			_ => null,
+		};
+		if (blocks == null) return tile;
+		var list = blocks.ToList();
+		if (list.Count == 0) return tile;
+
+		var expanded = new BlockListToolbarTile { Blocks = list };
+		if (tile is BlockToolbarTile source) expanded.LastSelectedBlock = source.LastSelectedBlock;
+		expanded.Icon = tile.Icon;
+		expanded.Overlays = tile.Overlays;
+		if (System.Threading.Interlocked.Increment(ref ToolbarTilesNormalized) == 1)
+			GameLog.Instance.Info($"engine: expanded a {tile.GetType().Name} into {list.Count} explicit block choices for the server toolbar request");
+		return expanded;
+	}
+
 	/// <summary>The state machine type a peer names: only a generated network story (one the metadata describes).</summary>
 	public static Type? Resolve(string typeName)
 	{
diff -ruN a/Y51_SE2Online/Engine/Y51PeerTransport.cs b/Y51_SE2Online/Engine/Y51PeerTransport.cs
--- a/Y51_SE2Online/Engine/Y51PeerTransport.cs	2026-12-07 23:44:13.217593500 +0100
+++ b/Y51_SE2Online/Engine/Y51PeerTransport.cs	2026-12-07 23:44:14.589204300 +0100
@@ -880,7 +880,7 @@
 	{
 		if (story is StoryProgress.Complete complete) return new StoryOut { Id = id, Completion = complete.Completion };
 		var move = (StoryProgress.Move)story;
-		var captured = OwnStories.Capture(id, move.StateMachine, Host.Ids, out string? why);
+		var captured = OwnStories.Capture(id, move.StateMachine, Host.Ids, Host.IsServer, out string? why);
 		if (captured == null)
 		{
 			string name = OwnStories.Short(move.StateMachine.GetType().FullName ?? "?");
diff -ruN a/Y51_SE2Online/KeenNetcode/HostWorld.cs b/Y51_SE2Online/KeenNetcode/HostWorld.cs
--- a/Y51_SE2Online/KeenNetcode/HostWorld.cs	2026-12-07 23:44:13.393594500 +0100
+++ b/Y51_SE2Online/KeenNetcode/HostWorld.cs	2026-12-07 23:44:14.599785700 +0100
@@ -454,6 +454,7 @@
 		UpdatePings();
 		UpdateHacks(session);
 		UpdateTrades(session);
+		Y51_SE2Online.Dedicated.DockUnload.Tick(session);
 		UpdateWater(session);
 		UpdatePunches();
 		UpdateVoicePositions();
diff -ruN a/Y51_SE2Online/MpPlugin.cs b/Y51_SE2Online/MpPlugin.cs
--- a/Y51_SE2Online/MpPlugin.cs	2026-12-07 23:44:13.289507700 +0100
+++ b/Y51_SE2Online/MpPlugin.cs	2026-12-07 23:44:14.610862500 +0100
@@ -93,7 +93,7 @@
 
 	// The game's -plugins: loader adds a plugin assembly to the engine's type index before constructing it; Pulsar does
 	// not. Without the index, every world that builds one of this plugin's components fails to load.
-	private void RegisterMetadata()
+	private void RegisterMetadata(string[] launchArgs)
 	{
 		var assembly = typeof(MpPlugin).Assembly;
 		var metadata = Keen.VRage.Library.Utils.Singleton<Keen.VRage.Library.Reflection.MetadataManager>.Instance;
@@ -101,10 +101,53 @@
 		{
 			return;
 		}
+		if (OperatingSystem.IsLinux() && launchArgs.Contains("-y51headless"))
+		{
+			RegisterHeadlessMetadata(metadata);
+			_log.Info("registered headless component metadata without scanning the Windows UI plugin types");
+			return;
+		}
 		metadata.PushContext(assembly);
 		_log.Info("registered with the game's type index (the plugin loader did not)");
 	}
 
+	private static void RegisterHeadlessMetadata(Keen.VRage.Library.Reflection.MetadataManager metadata)
+	{
+		var indexAssembly = System.Reflection.Emit.AssemblyBuilder.DefineDynamicAssembly(
+			new AssemblyName("Y51_SE2Online.HeadlessMetadata"),
+			System.Reflection.Emit.AssemblyBuilderAccess.Run);
+		indexAssembly.SetCustomAttribute(new System.Reflection.Emit.CustomAttributeBuilder(
+			typeof(Keen.VRage.Library.Reflection.IndexMetadataAttribute).GetConstructor(Type.EmptyTypes),
+			Array.Empty<object>()));
+		var module = indexAssembly.DefineDynamicModule("HeadlessMetadata");
+		var moduleAttribute = typeof(Keen.VRage.Library.Reflection.ModuleIndexedAttributesAttribute);
+		var moduleAttributeConstructor = moduleAttribute.GetConstructor(new[] { typeof(Type), typeof(Type[]), typeof(string[]) });
+		module.SetCustomAttribute(new System.Reflection.Emit.CustomAttributeBuilder(moduleAttributeConstructor, new object[]
+		{
+			typeof(Keen.VRage.DCS.Internal.IndexedComponentAttribute),
+			new Type[]
+			{
+				typeof(NametagMarkerProvider),
+				typeof(HeadlessEngine.HeadlessParallelInitComponent),
+				typeof(HeadlessEngine.ServerParallelInitComponent),
+				typeof(WorldSocial.WorldSocialSaveComponent)
+			},
+			Array.Empty<string>()
+		}));
+		module.SetCustomAttribute(new System.Reflection.Emit.CustomAttributeBuilder(moduleAttributeConstructor, new object[]
+		{
+			typeof(Keen.VRage.Library.Threading.WithLifetimeAdapterAttribute),
+			new Type[]
+			{
+				typeof(NametagMarkerProvider),
+				typeof(Y51_SE2Online.Engine.Y51ServerTransport),
+				typeof(Y51_SE2Online.Engine.Y51ClientTransport)
+			},
+			Array.Empty<string>()
+		}));
+		metadata.PushContext(indexAssembly);
+	}
+
 	private void Init(PluginHost host)
 	{
 		string gameVersion = GameVersion();
@@ -113,7 +156,7 @@
 		{
 			_log.Warn($"game version {gameVersion} differs from the build this plugin was compiled and verified against ({HookTargets.GameBuild})");
 		}
-		RegisterMetadata();
+		RegisterMetadata(host.Args ?? Array.Empty<string>());
 		Instance = this;
 		LaunchArgs = host.Args ?? Array.Empty<string>();
 		_options = new MpOptions();
diff -ruN a/Y51_SE2Online.csproj b/Y51_SE2Online.csproj
--- a/Y51_SE2Online.csproj	2026-12-07 23:44:12.224271200 +0100
+++ b/Y51_SE2Online.csproj	2026-12-07 23:44:22.162726800 +0100
@@ -2,10 +2,11 @@
   <PropertyGroup>
     <!-- Side builds (obj-linux and similar) must not be compiled into the plugin. -->
     <DefaultItemExcludes>$(DefaultItemExcludes);obj*/**;bin*/**</DefaultItemExcludes>
-    <TargetFramework>net9.0</TargetFramework>
+    <TargetFramework>net10.0</TargetFramework>
     <PlatformTarget>x64</PlatformTarget>
     <Platforms>x64</Platforms>
     <LangVersion>13.0</LangVersion>
+    <DefineConstants>$(DefineConstants);PULSAR</DefineConstants>
     <Nullable>disable</Nullable>
     <ImplicitUsings>disable</ImplicitUsings>
     <AllowUnsafeBlocks>true</AllowUnsafeBlocks>
@@ -19,12 +20,13 @@
   </PropertyGroup>
 
   <PropertyGroup Condition="'$(SE2Bin)' == ''">
-    <SE2Bin>G:\SteamLibrary\steamapps\common\SpaceEngineers2\Game2</SE2Bin>
+    <SE2Bin>/home/container/steamapps/common/SpaceEngineers2/Game2</SE2Bin>
   </PropertyGroup>
 
   <ItemGroup>
     <PackageReference Include="Lib.Harmony" Version="2.4.2" />
     <PackageReference Include="Krafs.Publicizer" Version="2.3.0" PrivateAssets="all" />
+
   </ItemGroup>
 
   <ItemGroup>
@@ -36,6 +38,7 @@
     <Publicize Include="VRage.Physics" IncludeVirtualMembers="false" />
   </ItemGroup>
   <ItemGroup>
+    <Compile Remove="Properties\IgnoresAccessChecksToAttribute.cs" />
     <None Update="Content\**\*" CopyToOutputDirectory="PreserveNewest" />
     <None Remove="Tools\**" />
   </ItemGroup>
diff -ruN a/Y51_SE2Online.xml b/Y51_SE2Online.xml
--- a/Y51_SE2Online.xml	1970-01-01 01:00:00.000000000 +0100
+++ b/Y51_SE2Online.xml	2026-12-07 23:44:14.624771700 +0100
@@ -0,0 +1,14 @@
+<?xml version="1.0"?>
+<PluginData xmlns:xsd="http://www.w3.org/2001/XMLSchema" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xsi:type="GitHubPlugin">
+  <Id>5EA5AFEC-6B23-44C1-91C4-A5FB5A68090B</Id>
+  <RepoId>yellow5111/SE2Online</RepoId>
+  <FriendlyName>SE2 Online Linux headless (experimental)</FriendlyName>
+  <Author>Local custom build</Author>
+  <Tooltip>Experimental headless Linux port using Pulsar and LinuxCompat</Tooltip>
+  <Description>Custom Space Engineers 2 multiplayer dedicated server plugin for Linux headless using SE2 Online. Includes experimental docked-connector item transfer: exactly one paired connector must have Eject Items on to choose the transfer direction. Turn Eject Items off before disconnecting; items left in the active connector may be ejected into space or onto the ground. See the project README for details.</Description>
+  <SourceDirectories><Directory>Y51_SE2Online</Directory><Directory>Properties</Directory></SourceDirectories>
+  <DefineConstants>PULSAR</DefineConstants>
+  <Asset Name="AssetFolder" Path="Y51_SE2Online/Content" />
+  <Asset Name="GeneratorStub" Path="Pulsar/VRage.Library.Generator.dll" Reference="true" Sha256="379c2109e35d660709feb5f45fec19ba5df36e462f8ade75790ef828fa3b224f" />
+  <Hidden>false</Hidden>
+</PluginData>
__SE2_LINUX_PATCH_END__
echo "Applying Linux headless changes ..."
if ! (cd "$STAGE" && patch -p1 --dry-run --silent < "$TMP/linux.patch" >/dev/null); then
  (cd "$STAGE" && patch -p1 --dry-run < "$TMP/linux.patch") || true
  die "the Linux patch no longer fits this upstream version. Nothing was changed."
fi
(cd "$STAGE" && patch -p1 --no-backup-if-mismatch --silent < "$TMP/linux.patch")

mkdir -p "$STAGE/Pulsar"
cp "$ROOT_SRC/Pulsar/VRage.Library.Generator.dll" "$STAGE/Pulsar/" || die "Pulsar/VRage.Library.Generator.dll missing upstream"
echo "$GENERATOR_SHA  $STAGE/Pulsar/VRage.Library.Generator.dll" | sha256sum -c --status \
  || die "VRage.Library.Generator.dll changed upstream; update GENERATOR_SHA in the patch's Y51_SE2Online.xml first."
[[ -f "$ROOT_SRC/LICENSE" ]] && cp "$ROOT_SRC/LICENSE" "$STAGE/LICENSE"

echo
echo "Ready to replace $PLUGIN"
echo "  ${OLD_VERSION:-unknown}  ->  $NEW_VERSION"
if [[ "$YES" -eq 0 ]]; then
  read -r -p "Is the server stopped and the world backed up? [y/N] " answer
  [[ "$answer" == [yYjJ]* ]] || die "aborted. Nothing was changed."
fi

BACKUP="$PLUGIN.bak-${OLD_VERSION:-old}-$(date +%Y%m%d-%H%M%S)"
mv -- "$PLUGIN" "$BACKUP"
mv -- "$STAGE" "$PLUGIN"
# Same owner and permissions as before, so the container user can read it.
chown -R --reference="$BACKUP" "$PLUGIN" 2>/dev/null || true
chmod -R u+rwX,go+rX "$PLUGIN"

echo
echo "Done: SE2 Online $NEW_VERSION installed."
echo "Old version kept in: $BACKUP"
echo "Start the server; Pulsar recompiles the plugin on the first start (takes longer)."
echo "Rollback: stop server, then:  rm -rf '$PLUGIN' && mv '$BACKUP' '$PLUGIN'"
exit 0
}
