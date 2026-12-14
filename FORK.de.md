# Über diesen Fork

Dies ist ein Fork von [EspGCreunix/Space-Engineers-2-Pterodactyl-Egg](https://github.com/EspGCreunix/Space-Engineers-2-Pterodactyl-Egg) mit Korrekturen für den Betrieb unter **Pelican Panel** / Pterodactyl auf Linux.

English version: [FORK.md](FORK.md)

## Änderungen gegenüber Upstream

| Bereich | Änderung |
|---|---|
| Installer | Upstream wurde von `se2online-pterodactyl` umbenannt; der Installer konnte das Projekt nicht mehr entpacken (`Could not unpack project sources`). Alle Download-URLs zeigen jetzt auf diesen Fork. |
| Laufzeit-Image | `ghcr.io/meigrafd/se2online-pulsar:latest`, gebaut von `.github/workflows/publish-image.yml`. Der Entrypoint lädt das Startskript aus diesem Fork. |
| `run-se2online-pulsar.sh` | Sicherer Steam-Login, Log-Spiegelung in die Konsole, sauberer Stopp (siehe unten). |
| `Y51_SE2Online/` | Aktuelles SE2-Online-Plugin (Upstream-Egg: 0.18.3) mit den Linux-Headless-Änderungen, per GitHub Action aktuell gehalten und im Image enthalten. |
| `.github/workflows/update-plugin.yml` | Prüft alle 15 Minuten auf eine neue SE2-Online-Version und neue LinuxCompat-Commits, aktualisiert `Y51_SE2Online/` und `linux-compat2/` und baut ein neues Image. |
| `tools/update-se2online-plugin.sh` | Aktualisiert einen Plugin-Ordner auf die neueste SE2-Online-Version (vom Workflow genutzt; auch von Hand auf dem Host nutzbar). |
| `patches/se2online-linux-headless.patch` | Die Linux-Headless-Änderungen als Patch gegen die aktuelle SE2-Online-Version. |
| `linux-compat2/` | LinuxCompat-Quellcode ([CometWorks/linux-compat2](https://github.com/CometWorks/linux-compat2)) samt lokalen Korrekturen, im Image enthalten. |
| `tools/update-linux-compat.sh`, `patches/linux-compat/` | Aktualisiert `linux-compat2/` von Upstream und wendet Korrekturen an, die Upstream noch nicht veröffentlicht hat (z. B. nach einem Spiel-Update). |

## Einrichtung

1. `egg-se2online-pterodactyl.json` im Panel importieren (oder beim bestehenden Egg Docker-Image und Installationsskript aus dieser Datei übernehmen).
2. Server wie in [README.md](README.md) beschrieben anlegen. Der Startbefehl bleibt `bash ./run-se2online-pulsar.sh`.

Bestehende Server: Der Entrypoint ersetzt `run-se2online-pulsar.sh` bei jedem Start durch die Version aus diesem Fork, und das Startskript installiert das Plugin aus dem Image (siehe unten).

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

## Automatische Plugin-Updates

Spieler können nur mit **exakt** der SE2-Online-Version des Servers beitreten, der Server muss neuen Versionen also schnell folgen.

1. Der Workflow **Update SE2 Online plugin** (`.github/workflows/update-plugin.yml`) läuft alle 15 Minuten (GitHub verzögert oder überspringt geplante Läufe manchmal, es kann also länger dauern; bei Eile manuell starten). Er lädt [yellow5111/SE2Online](https://github.com/yellow5111/SE2Online) und, falls sich die Version geändert hat, wendet den Linux-Patch an, committet `Y51_SE2Online/` und baut ein neues Image `ghcr.io/meigrafd/se2online-pulsar:latest` (zusätzlich mit Tag `plugin-<version>`).
2. Bei jedem Start zieht Wings das aktuelle Image. `run-se2online-pulsar.sh` vergleicht das Plugin im Image mit dem im Server-Volume und ersetzt es, wenn sie sich unterscheiden. Der alte Ordner bleibt als `Y51_SE2Online.bak-<version>-<datum>` erhalten (die neuesten 3).
3. Nach einem neuen Release also: Workflow abwarten (oder von Hand starten), dann **Server neu starten**. Mit einem täglichen Neustart als Pelican-Zeitplan läuft das komplett automatisch.

**Von Hand starten:** GitHub → *Actions* → *Update SE2 Online plugin* → *Run workflow*. Optionen: `ref` (SE2Online-Branch/-Tag/-Commit, Standard `main`), `force` (neu installieren, auch bei gleicher Version oder neuen Engine-Komponenten upstream), `rebuild` (Image auch ohne Plugin-Änderung bauen).

**Wenn der Workflow fehlschlägt:** Meist passt der Linux-Patch nicht mehr auf den neuen Upstream-Code, oder Upstream hat Engine-Komponenten hinzugefügt, die der Patch registrieren muss. Es wird nichts geändert, der Server behält die bisherige Version; GitHub schickt eine Benachrichtigung. Dann muss der Patch von Hand portiert werden (mit Rejects anwenden, korrigieren, `patches/…` und die Kopie in `tools/update-se2online-plugin.sh` neu erzeugen).

**Abschalten:** Für einen Server die Umgebungsvariable `SE2_PLUGIN_SYNC=0` setzen, um die Ordner `Y51_SE2Online` und `CometWorks/linux-compat2` selbst zu verwalten.

**Zurückrollen:** Den alten Image-Tag (`ghcr.io/meigrafd/se2online-pulsar:plugin-<version>`) als Docker-Image des Servers eintragen, oder den Server stoppen und mit `SE2_PLUGIN_SYNC=0` einen `Y51_SE2Online.bak-…`-Ordner zurückschieben.

### LinuxCompat

LinuxCompat macht SE2 unter Linux lauffähig; Pulsar kompiliert es bei jedem Start aus dem Quellcode. SteamCMD aktualisiert das Spiel ebenfalls bei jedem Start, und ein Spiel-Update kann Schnittstellen ändern, die LinuxCompat umsetzt. Pulsar bricht dann mit `Failed to build LinuxCompat … does not implement interface member …` ab, bis LinuxCompat angepasst ist.

- Derselbe Workflow hält `linux-compat2/` aktuell: Er lädt [CometWorks/linux-compat2](https://github.com/CometWorks/linux-compat2) (`main` oder die Eingabe `linux_compat_ref`) und wendet die Patches aus `patches/linux-compat/` an.
- Das Image enthält es unter `/opt/se2online/linux-compat2`; das Startskript ersetzt `CometWorks/linux-compat2` im Volume, wenn es sich unterscheidet (Sicherung `linux-compat2.bak-<version>-<datum>`, die neuesten 3).
- **Wenn ein Spiel-Update LinuxCompat bricht** und Upstream noch keine Korrektur hat: die Korrektur als Patch (Pfade `a/ClientPlugin/…`, z. B. aus einem offenen Upstream-Pull-Request: `gh pr diff <nummer> -R CometWorks/linux-compat2`) nach `patches/linux-compat/` legen und pushen. Die erste Zeile des Patches ist `Upstream-PR: CometWorks/linux-compat2#<nummer>` (siehe [patches/linux-compat/README.md](patches/linux-compat/README.md)). Der nächste Workflow-Lauf baut ein neues Image; danach den Server neu starten.
- Sobald dieser Pull Request gemergt ist oder Upstream die Korrektur unverändert enthält, überspringt das Tool den Patch und meldet, dass er gelöscht werden kann. Passt ein Patch auf keine dieser Arten, schlägt der Workflow fehl (LinuxCompat bleibt wie es ist; SE2-Online-Plugin-Updates kommen trotzdem durch).

## Plugin-Änderungen

Änderungen gegenüber Upstream [yellow5111/SE2Online](https://github.com/yellow5111/SE2Online):

| Datei | Änderung |
|---|---|
| `Dedicated/HeadlessEngine.cs` | Unter Linux LinuxCompat-Plattformkomponenten statt der Windows-Komponenten |
| `MpPlugin.cs` | Engine-Komponenten des Plugins für den Linux-Headless-Modus explizit registrieren |
| `Engine/OwnStories.cs`, `Engine/Y51PeerTransport.cs` | Toolbar-Anfragen mit Mod-Blöcken in eine vom Server akzeptierte Form bringen |
| `Dedicated/DockUnload.cs` (neu), `KeenNetcode/HostWorld.cs`, `Dedicated/DedicatedConfig.cs` | Optionales automatisches Entladen angedockter Schiffe (`AutoUnloadDockedShips`) |
| `Y51_SE2Online.csproj`, `Y51_SE2Online.xml` | Build-Einstellungen und Plugin-Beschreibung für Pulsar unter Linux |

## Update-Skript `tools/update-se2online-plugin.sh`

Normalerweise nicht nötig (der Workflow nutzt es). Von Hand: auf dem Docker-Host als root ausführen, Spielserver **gestoppt** und `SE2_PLUGIN_SYNC=0` gesetzt, sonst ersetzt der nächste Start den Ordner wieder durch das Plugin aus dem Image:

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
- **Plugin-Build:** Der Workflow kann das Plugin nicht kompilieren (braucht die Spieldateien). Der erste Serverstart nach einem Update zeigt, ob Pulsar es baut; falls nicht, zurückrollen (siehe oben).
- Nach dem ersten erfolgreichen Start die Panel-Variable **Starting Scenario** leeren, sonst legt ein Neustart evtl. eine neue Welt an.

## Fehlersuche

| Symptom | Ursache / Lösung |
|---|---|
| Konsole bleibt nach `Cached credentials not found.` stehen | SteamCMD wartet auf das Passwort: eingeben und Enter drücken |
| `Invalid Password`, obwohl es stimmt | Sonderzeichen prüfen (siehe oben) |
| Server bleibt auf „Starting“ | Erster Start mit neuer Welt dauert lange; prüfen, ob das aktuelle Startskript läuft |
| `Killed` beim Stoppen | Normal, so beendet sich Pulsar. Die Welt wird vorher gespeichert (`durable native save completed`) |
| Exit-Code 1 direkt nach `SteamAPI_Init`; `pulsar/Modern/info.log` zeigt `Failed to build LinuxCompat` | Ein Spiel-Update hat Schnittstellen von LinuxCompat geändert, siehe [LinuxCompat](#linuxcompat) |

## Lizenzen

- Egg: MIT, siehe [LICENSE](LICENSE).
- SE2 Online: siehe [Y51_SE2Online/LICENSE](Y51_SE2Online/LICENSE). Ändern und Weitergeben ist erlaubt, aber nur kostenlos und mit beiliegendem Lizenztext.
- LinuxCompat: AGPL-3.0, siehe [linux-compat2/LICENSE](linux-compat2/LICENSE); die lokalen Änderungen liegen in `patches/linux-compat/`.
