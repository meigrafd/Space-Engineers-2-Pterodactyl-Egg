# Über diesen Fork

Dies ist ein Fork von [EspGCreunix/Space-Engineers-2-Pterodactyl-Egg](https://github.com/EspGCreunix/Space-Engineers-2-Pterodactyl-Egg) mit Korrekturen für den Betrieb unter **Pelican Panel** / Pterodactyl auf Linux.

English version: [FORK.md](FORK.md)

## Änderungen gegenüber Upstream

| Bereich | Änderung |
|---|---|
| Installer | Upstream wurde von `se2online-pterodactyl` umbenannt; der Installer konnte das Projekt nicht mehr entpacken (`Could not unpack project sources`). Alle Download-URLs zeigen jetzt auf diesen Fork. |
| Laufzeit-Image | `ghcr.io/meigrafd/se2online-pulsar:latest`, gebaut von `.github/workflows/publish-image.yml`. Der Entrypoint lädt das Startskript aus diesem Fork. |
| `run-se2online-pulsar.sh` | Sicherer Steam-Login, Log-Spiegelung in die Konsole, sauberer Stopp (siehe unten). |
| `Y51_SE2Online/` | SE2-Online-Plugin **0.18.14** (Upstream-Egg: 0.18.3) mit den Linux-Headless-Änderungen. |
| `tools/update-se2online-plugin.sh` | Aktualisiert das Plugin eines bestehenden Servers auf die neueste SE2-Online-Version. |
| `patches/se2online-linux-headless.patch` | Die Linux-Headless-Änderungen als Patch gegen SE2 Online 0.18.14. |

## Einrichtung

1. `egg-se2online-pterodactyl.json` im Panel importieren (oder beim bestehenden Egg Docker-Image und Installationsskript aus dieser Datei übernehmen).
2. Server wie in [README.md](README.md) beschrieben anlegen. Der Startbefehl bleibt `bash ./run-se2online-pulsar.sh`.

Bestehende Server: Der Entrypoint ersetzt `run-se2online-pulsar.sh` bei jedem Start durch die Version aus diesem Fork. Einen vorhandenen Ordner `Y51_SE2Online` überschreibt der Installer **nicht**; dafür das Update-Skript (unten) verwenden.

## Startskript `run-se2online-pulsar.sh`

**Steam-Login mit Sonderzeichen**
- Benutzername und Passwort stehen nicht mehr auf der SteamCMD-Kommandozeile, wo Zeichen wie `$ ! ; ' ( ) { } :` verfälscht wurden.
- Sie landen in einem kleinen SteamCMD-Skript unter `/tmp`, nur für den Server-Benutzer lesbar und direkt nach dem Update gelöscht. Das persistente Volume wird nie berührt.
- Taucht das Passwort im Update-Log auf, wird es durch `********` ersetzt. Der Spielprozess erhält die Steam-Zugangsdaten nicht.

**Login über die Konsole (empfohlen)**
- `STEAM_PASSWORD` darf leer bleiben. SteamCMD fragt dann Passwort und Steam-Guard-Code in der Konsole ab.
- Eine vollständige Installation wird über Steams Manifest erkannt (`appmanifest_1133870.acf`, `StateFlags` = `4`).
- Steam merkt sich den Login; danach reicht der Benutzername.

**Panel erkennt „Server läuft“**
- SE2 Online schreibt seine Meldungen nach `dedicated-console.jsonl` statt in die Konsole, daher blieb der Server auf „Starting“.
- Das Skript verfolgt diese Datei und gibt jede neue Zeile als `[Level] message` aus, auch `dedicated: configuration loaded from …`.

**Sauberer Stopp**
- Pulsar beendet das Spiel nach dem Speichern mit SIGKILL (so gewollt, siehe LinuxCompat `LinuxProcessTermination`).
- Nach einem Panel-Stopp meldet das Skript „Server stopped normally“ und endet mit 0 statt 137. Ein echter Absturz behält seinen Exit-Code.

**Austausch im laufenden Betrieb** – das ganze Skript ist in `{ … }` gekapselt, bash liest es vor der Ausführung komplett ein.

## Plugin 0.18.14

Spieler können nur mit **exakt** der SE2-Online-Version des Servers beitreten. Änderungen gegenüber Upstream [yellow5111/SE2Online](https://github.com/yellow5111/SE2Online):

| Datei | Änderung |
|---|---|
| `Dedicated/HeadlessEngine.cs` | Unter Linux LinuxCompat-Plattformkomponenten statt der Windows-Komponenten |
| `MpPlugin.cs` | Engine-Komponenten des Plugins für den Linux-Headless-Modus explizit registrieren |
| `Engine/OwnStories.cs`, `Engine/Y51PeerTransport.cs` | Toolbar-Anfragen mit Mod-Blöcken in eine vom Server akzeptierte Form bringen |
| `Dedicated/DockUnload.cs` (neu), `KeenNetcode/HostWorld.cs`, `Dedicated/DedicatedConfig.cs` | Optionales automatisches Entladen angedockter Schiffe (`AutoUnloadDockedShips`) |
| `Y51_SE2Online.csproj`, `Y51_SE2Online.xml` | Build-Einstellungen und Plugin-Beschreibung für Pulsar unter Linux |

## Update-Skript `tools/update-se2online-plugin.sh`

Auf dem Docker-Host als root ausführen, Spielserver **gestoppt**:

```bash
apt install curl tar patch                                     # falls nötig
bash update-se2online-plugin.sh /pfad/zum/server/volume          # neueste Version
bash update-se2online-plugin.sh /pfad/zum/server/volume <commit> # bestimmter Commit
```

Das Server-Volume ist der Ordner, der `Y51_SE2Online` enthält. Optionen: `-y` ohne Rückfrage, `-f` auch bei gleicher Version oder neuen Engine-Komponenten.

Ablauf: herunterladen und Versionen vergleichen → Abbruch, wenn Upstream unbekannte Engine-Komponenten hinzugefügt hat → Probelauf, dann Linux-Patch anwenden (im Skript eingebettet, identisch mit `patches/…`) → `Pulsar/VRage.Library.Generator.dll` prüfen → alten Ordner als `Y51_SE2Online.bak-<version>-<datum>` behalten. Am Ende gibt das Skript den Rollback-Befehl aus. Der erste Start nach einem Update dauert länger, weil Pulsar das Plugin neu kompiliert.

## Bekannte Einschränkungen

- **`"` im Steam-Passwort:** kann SteamCMD nicht lesen. Passwort leer lassen und in der Konsole eingeben.
- **Nicht-ASCII-Zeichen (`ä ö ü ß § €`)** im Passwort scheitern vermutlich (SteamCMD läuft ohne UTF-8-Locale).
- **Benutzername:** den Steam-Kontonamen verwenden, nicht E-Mail oder Anzeigenamen.
- **Plugin 0.18.14:** hier noch nicht kompiliert getestet; der erste Serverstart zeigt, ob Pulsar es baut.
- Nach dem ersten erfolgreichen Start die Panel-Variable **Starting Scenario** leeren, sonst legt ein Neustart evtl. eine neue Welt an.

## Fehlersuche

| Symptom | Ursache / Lösung |
|---|---|
| Konsole bleibt nach `Cached credentials not found.` stehen | SteamCMD wartet auf das Passwort: eingeben und Enter drücken |
| `Invalid Password`, obwohl es stimmt | Sonderzeichen prüfen (siehe oben) |
| Server bleibt auf „Starting“ | Erster Start mit neuer Welt dauert lange; prüfen, ob das aktuelle Startskript läuft |
| `Killed` beim Stoppen | Normal, so beendet sich Pulsar. Die Welt wird vorher gespeichert (`durable native save completed`) |

## Lizenzen

- Egg: MIT, siehe [LICENSE](LICENSE).
- SE2 Online: siehe [Y51_SE2Online/LICENSE](Y51_SE2Online/LICENSE). Ändern und Weitergeben ist erlaubt, aber nur kostenlos und mit beiliegendem Lizenztext.
