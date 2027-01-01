# Copilot Code Review Instructions

Dieses Repository enthält `sysupdate.sh` – ein universelles, idempotentes Bash-Wartungsskript für Headless-Linux-Server und -Desktops (APT- und DNF-Familien inkl. Derivate über `ID_LIKE`). Es wird typischerweise per `curl -fsSL ... | sudo bash -s -- ...` ausgeführt.

Prüfe Pull Requests gezielt auf echte Bugs und folgende Kriterien – vermeide rein kosmetische Stil-Kommentare und schlage keine Scope-Erweiterungen vor (z. B. keine Unterstützung für Arch/Alpine, kein `docker system prune`, keine Umschreibung auf POSIX `sh`).

## 1. `set -Eeuo pipefail` & Fehlerbehandlung

* **Keine `pipefail`-/`SIGPIPE`-Fallen:** Vermeide `cmd | grep -q ...` (kann Exit-Code `141` auslösen, wenn `grep -q` vorzeitig schließt). Ausgaben vorab in einer Variable speichern und per Bash-Regex/Pattern prüfen.
* **Keine `cond && cmd`-Endzeilen in Funktionen:** Als letzter Befehl einer Funktion führt eine falsche Bedingung zu Exit-Code `1` und bricht das Skript unter `set -e` ab. Immer `if ...; then ...; fi` verwenden.
* **Variablen & Temp-Dateien:** Keine unquotierten Expansionen oder Word-Splitting (ShellCheck `-x -S warning` muss fehlerfrei bleiben). Jede per `mktemp` erzeugte Datei muss über `TMP_FILES` im `EXIT`-Trap aufgeräumt werden.

## 2. Stdin-Sicherheit (`curl | bash`) & Non-Interactive-Betrieb

* **Stdin-Schutz:** Alle Paketmanager-, CLI- und Systembefehle (`apt-get`, `nala`, `dpkg`, `dnf`, `pro`, `ua`, `journalctl`) müssen `</dev/null` erhalten, damit sie nicht den über Stdin gepipten Skriptcode konsumieren.
* **Keine interaktiven Prompts:** `DEBIAN_FRONTEND=noninteractive`, `NEEDRESTART_MODE=a`, `UCF_FORCE_CONFOLD=1` sowie `--force-confdef` / `--force-confold` müssen für `apt-get`, `dpkg` und `nala` erhalten bleiben.

## 3. Bash-Portabilität & Distro-Eigenheiten

* **Zielplattformen:** Ubuntu 22.04–26.04, Debian 11–13, AlmaLinux/Rocky/RHEL/CentOS/Oracle 8–10, Fedora (DNF 4 & DNF 5).
* **Locale-Unabhängigkeit:** Beim Parsen von Befehlsausgaben (`apt-cache`, `dpkg-query`, `dpkg --audit`, `dnf --version`, `rpm`, `pro status`, `nala --help`) immer `LC_ALL=C` (bei `nala` zusätzlich `NO_COLOR=1`) erzwingen.
* **`nala`-Besonderheiten:** `nala` nutzt Typer/Click – Optionen wie `-y`, `--no-update` und `--option` müssen **hinter** dem Unterbefehl stehen (`nala upgrade -y`), niemals davor. Ältere Versionen (z. B. `0.11.x` auf Ubuntu 22.04) kennen weder `full-upgrade` noch `autopurge`; Feature-Erkennung beibehalten.
* **APT-Fallback:** Immer `apt-get autoremove --purge -y` statt `apt-get autopurge` nutzen.
* **DNF 5:** `dnf5-plugin-automatic` liest `/etc/dnf/automatic.conf` (keine Drop-ins unter `/etc/dnf/automatic.conf.d/`).
* **SELinux:** Nach dem Schreiben oder Ändern von Konfigurationsdateien unter `/etc/` muss `restore_selinux_context` aufgerufen werden.

## 4. Minimal-Images, Abhängigkeiten & Locking

* **Keine vorausgesetzten Pakete:** Tools wie `cmp`, `fuser`, `pgrep`, `flock`, `python3`, `jq`, `pro`/`ua`, `needs-restarting` oder ein aktives `systemd` (`/run/systemd/system`) können auf minimierten VPS- oder Container-Images fehlen. Immer `command -v` / `has_systemd` prüfen und Fallbacks erhalten (`files_equal` statt direktem `cmp`).
* **Fehlende Pflicht-Abhängigkeiten aktiv nachholen:** Ist `--pro-token` gesetzt und `pro`/`ua` fehlt auf Ubuntu, muss `ubuntu-pro-client` nachinstalliert und danach ein zusätzliches `apt-get update` für ESM-Quellen ausgeführt werden.
* **Lock-Prüfung ohne Fehlalarme:**
  * `unattended-upgrade-shutdown` (15-Zeichen-Kernelname `unattended-upgr`) läuft dauerhaft ohne APT-Lock und darf `wait_for_apt` niemals blockieren.
  * Lesende `rpm`-Prozesse (z. B. Monitoring) dürfen `wait_for_dnf` nicht blockieren.
  * Auto-Update-Timer (`apt-daily*`, `dnf*-automatic.timer`) immer erst **nach** dem manuellen Upgrade aktivieren, um Selbst-Locking zu vermeiden.

## 5. Idempotenz & Konfigurationssicherheit

* **Keine unnötigen Neustarts:** `systemd-journald` und `docker` nur neu starten, wenn sich die Zieldatei inhaltlich geändert hat.
* **Sicheres JSON-Merging (`/etc/docker/daemon.json`):** Bestehende Schlüssel und fremde `log-driver` unangetastet lassen, zeitgestempeltes Backup vor dem Überschreiben anlegen, leere Temp-Dateien abfangen. Im `jq`-Zweig Bindestrich-Keys immer mit `.["log-opts"]` adressieren und auf `type == "object"` prüfen.
* **INI-Dateien:** In `/etc/dnf/automatic.conf` keine doppelten Schlüssel erzeugen.

## 6. Sicherheit & Repo-Standards

* Niemals echte Tokens, Zugangsdaten oder IP-Adressen im Code oder in Kommentaren zulassen.
* Alle `.sh`-Dateien müssen `LF`-Zeilenenden nutzen und `bash -n` sowie `shellcheck -x -S warning` bestehen.
