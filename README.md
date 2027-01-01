# auto-update-script

[![Lint Shell Scripts](https://github.com/gbzret4d/auto-update-script/actions/workflows/lint.yml/badge.svg)](https://github.com/gbzret4d/auto-update-script/actions/workflows/lint.yml)

Universelles, idempotentes Bash-Skript zur automatisierten Systemwartung auf Linux-Servern und -Desktops.

## Unterstützte Systeme

* **APT-basiert:** Ubuntu, Debian sowie Derivate (`ID_LIKE`)
* **DNF-basiert:** AlmaLinux, Rocky Linux, RHEL, CentOS, Oracle Linux, Fedora (DNF 4 & DNF 5)

## Funktionen

* **Paket-Updates & Bereinigung:** Vollständiges, speicherschonendes System-Upgrade direkt über `apt-get` (`full-upgrade`, `autoremove --purge`, `clean`) bzw. `dnf` (`upgrade`, `autoremove`, `clean all`). Optionale Komfort-Pakete (`fastfetch`, `nala`) werden getrennt von Pflicht-Paketen installiert, sodass Fehler bei optionalen Paketen das Upgrade nicht abbrechen.
* **Automatische Sicherheitsupdates:** Richtet `unattended-upgrades` (APT) bzw. `dnf-automatic` / `dnf5-automatic` (DNF) ein und aktiviert die Timer erst nach dem laufenden Upgrade.
* **Lock- & Fehler-Schutz:** `flock`-Prozesssperre mit sauberer Freigabe beim Beenden, APT-/DNF-Lock-Warteschleife mit Anzeige von PID/Dienst (ohne Fehlalarm auf `unattended-upgrade-shutdown` oder lesende `rpm`-Abfragen), Retry-Logik bei kurzzeitigen Mirror-Aussetzern sowie `set -Eeuo pipefail` mit Fehler-Tracing.
* **Ubuntu Pro:** Verknüpft bei gesetztem `--pro-token` automatisch Ubuntu Pro (inkl. automatischer Nachinstallation von `ubuntu-pro-client` auf minimierten Images und Neuladen der ESM-Quellen).
* **CrowdSec-Fix (Ubuntu 26.04):** Stellt bekannte 404-`resolute`-Einträge automatisch auf das `any`-Repository inkl. Backup unter `/var/backups/` und APT-Pinning (`/etc/apt/preferences.d/crowdsec`) um.
* **Log-Begrenzung:** Setzt dauerhafte `systemd-journald`-Limits (`/etc/systemd/journald.conf.d/99-limits.conf`), bereinigt alte Journale fehlertolerant und konfiguriert bei vorhandenem `dockerd` eine sichere `json-file`-Log-Rotation in `/etc/docker/daemon.json` (inkl. zeitgestempeltem Backup, ohne bestehende Schlüssel oder fremde Log-Driver zu überschreiben; Snap-Docker wird übersprungen).
* **Reboot-Erkennung:** Prüft am Ende auf erforderliche Neustarts (`/var/run/reboot-required`, `needs-restarting` sowie Kernel-Versionsvergleich über `/boot/vmlinuz*` bzw. `rpm` als Fallback).

## Schnellstart

### Standard-Lauf

```bash
curl -fsSL [https://raw.githubusercontent.com/gbzret4d/auto-update-script/main/sysupdate.sh](https://raw.githubusercontent.com/gbzret4d/auto-update-script/main/sysupdate.sh) | sudo bash
```

*(Wenn du bereits als `root` eingeloggt bist, reicht `| bash` bzw. `| bash -s -- ...`.)*

### Server-Setup mit Ubuntu Pro, Auto-Reboot und knappen Journal-Limits

```bash
curl -fsSL [https://raw.githubusercontent.com/gbzret4d/auto-update-script/main/sysupdate.sh](https://raw.githubusercontent.com/gbzret4d/auto-update-script/main/sysupdate.sh) | \
  sudo bash -s -- --pro-token "DEIN_TOKEN" --auto-reboot --journal-max 20M --vacuum-time 1d --vacuum-size 1M
```

### Ohne Docker-Daemon-Neustart

```bash
curl -fsSL [https://raw.githubusercontent.com/gbzret4d/auto-update-script/main/sysupdate.sh](https://raw.githubusercontent.com/gbzret4d/auto-update-script/main/sysupdate.sh) | \
  sudo bash -s -- --no-docker-restart
```

### Direkt nach einem Push testen (Raw-Cache umgehen)

```bash
# Nur Syntax prüfen
curl -fsSL "[https://raw.githubusercontent.com/gbzret4d/auto-update-script/main/sysupdate.sh?$(date](https://raw.githubusercontent.com/gbzret4d/auto-update-script/main/sysupdate.sh?$(date) +%s)" | bash -n && echo "Syntax OK"

# Hilfe anzeigen
curl -fsSL "[https://raw.githubusercontent.com/gbzret4d/auto-update-script/main/sysupdate.sh?$(date](https://raw.githubusercontent.com/gbzret4d/auto-update-script/main/sysupdate.sh?$(date) +%s)" | bash -s -- --help
```

## Optionen & Umgebungsvariablen

Alle Optionen akzeptieren sowohl `--flag wert` als auch `--flag=wert` und überschreiben gleichnamige Umgebungsvariablen.

| CLI-Flag | Umgebungsvariable | Standard | Beschreibung |
|---|---|---|---|
| `--pro-token <TOKEN>` | `UBUNTU_PRO_TOKEN` | *(leer)* | Ubuntu-Pro-Token für `pro attach` (nur Ubuntu) |
| `--auto-reboot` | `AUTO_REBOOT` | `false` | Automatischen Neustart nach Kernel-Updates aktivieren |
| `--reboot-time <HH:MM\|now>` | `REBOOT_TIME` | `04:00` | Neustart-Uhrzeit für Ubuntu/Debian |
| `--journal-max <GRÖSSE>` | `JOURNAL_MAX_USE` | `50M` | Dauerhaftes Journal-Limit (`B`/`K`/`M`/`G`/`T`/`P`/`E`) |
| `--journal-max-file <GRÖSSE>` | `JOURNAL_MAX_FILE` | *(Automatik)* | Max. Größe je Journal-Datei (leer = 1/8 von `SystemMaxUse`) |
| `--journal-retention <ZEIT>` | `JOURNAL_RETENTION` | `7day` | Maximale Aufbewahrungsdauer im Journal |
| `--vacuum-time <ZEIT>` | `JOURNAL_VACUUM_TIME` | `7d` | Sofortige Bereinigung (`journalctl --vacuum-time`) |
| `--vacuum-size <GRÖSSE>` | `JOURNAL_VACUUM_SIZE` | `50M` | Sofortige Bereinigung (`journalctl --vacuum-size`) |
| `--docker-max-size <GRÖSSE>` | `DOCKER_LOG_MAX_SIZE` | `10m` | Max. Größe pro Docker-Container-Logdatei |
| `--docker-max-file <ANZAHL>` | `DOCKER_LOG_MAX_FILE` | `3` | Anzahl rotierter Docker-Logdateien pro Container |
| `--no-docker-log` | `DOCKER_LOG_ROTATE` | `true` | Docker-Log-Rotation überspringen |
| `--no-docker-restart` | `DOCKER_RESTART_ON_CHANGE` | `true` | Docker nach Änderung an `daemon.json` nicht neu starten |
| `-h`, `--help` | – | – | Hilfe anzeigen und beenden |

## Hinweise

* **Bestehende Docker-Container:** Neue Log-Limits aus `/etc/docker/daemon.json` gelten erst für neu erstellte Container. Laufende Container übernehmen sie beim nächsten Recreate (z. B. `docker compose up -d --force-recreate`).
