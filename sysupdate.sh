#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# sysupdate.sh - Universelles, idempotentes Linux-Update- & Wartungsskript
# Unterstützt: Ubuntu, Debian, AlmaLinux, Rocky Linux, RHEL, Fedora
#
# Funktionen:
#   - Automatische Distro-Erkennung (/etc/os-release)
#   - Optionales Ubuntu Pro Attach (überspringt, falls bereits aktiv)
#   - APT/DNF Lock-Warteschleife (verhindert Abbrüche durch Hintergrund-Updates)
#   - Einrichtung automatischer Sicherheitsupdates (unattended-upgrades / dnf-automatic)
#   - Dauerhafte systemd-journald-Limits + Bereinigung alter Logs
#   - Sichere Docker-Log-Rotation in /etc/docker/daemon.json (erhält bestehende Keys)
# ==============================================================================

# --- Standard-Konfiguration (per Env-Variable oder CLI-Flag überschreibbar) ---
UBUNTU_PRO_TOKEN="${UBUNTU_PRO_TOKEN:-}"
AUTO_REBOOT="${AUTO_REBOOT:-false}"                           # true = Server, false = Desktop
REBOOT_TIME="${REBOOT_TIME:-04:00}"                           # Neustart-Uhrzeit (Ubuntu/Debian)

JOURNAL_MAX_USE="${JOURNAL_MAX_USE:-50M}"                     # Dauerhaftes Journal-Limit
JOURNAL_MAX_FILE="${JOURNAL_MAX_FILE:-10M}"                   # Max. Größe je Journal-Datei
JOURNAL_RETENTION="${JOURNAL_RETENTION:-7day}"                # Max. Aufbewahrungsdauer
JOURNAL_VACUUM_TIME="${JOURNAL_VACUUM_TIME:-7d}"              # Sofortige Bereinigung (Alter)
JOURNAL_VACUUM_SIZE="${JOURNAL_VACUUM_SIZE:-50M}"             # Sofortige Bereinigung (Größe)

DOCKER_LOG_ROTATE="${DOCKER_LOG_ROTATE:-true}"                # Log-Rotation in daemon.json setzen
DOCKER_LOG_MAX_SIZE="${DOCKER_LOG_MAX_SIZE:-10m}"             # Max. Größe pro Container-Log
DOCKER_LOG_MAX_FILE="${DOCKER_LOG_MAX_FILE:-3}"               # Anzahl rotierter Logdateien
DOCKER_RESTART_ON_CHANGE="${DOCKER_RESTART_ON_CHANGE:-true}"  # Docker nur bei Änderung neu starten

TMP_FILES=()
cleanup() {
    if (( ${#TMP_FILES[@]} > 0 )); then
        rm -f "${TMP_FILES[@]}"
    fi
}
trap cleanup EXIT

log() {
    printf '\n==> %s\n' "$1"
}

usage() {
    cat <<'EOF'
Verwendung:
  sysupdate.sh [OPTIONEN]
  curl -fsSL <RAW-URL> | sudo bash -s -- [OPTIONEN]

Optionen:
  --pro-token <TOKEN>        Ubuntu-Pro-Token für 'pro attach' (nur Ubuntu)
  --auto-reboot              Automatischen Neustart nach Kernel-Updates aktivieren
  --reboot-time <HH:MM>      Neustart-Uhrzeit für Ubuntu/Debian (Standard: 04:00)
  --journal-max <GRÖSSE>     Dauerhaftes Journal-Limit (Standard: 50M)
  --journal-retention <ZEIT> Aufbewahrungsdauer für Journal (Standard: 7day)
  --vacuum-time <ZEIT>       Sofortiges journalctl --vacuum-time (Standard: 7d)
  --vacuum-size <GRÖSSE>     Sofortiges journalctl --vacuum-size (Standard: 50M)
  --docker-max-size <GRÖSSE> Max. Größe pro Docker-Logdatei (Standard: 10m)
  --docker-max-file <ANZAHL> Anzahl rotierter Docker-Logdateien (Standard: 3)
  --no-docker-log            Docker-Log-Rotation überspringen
  --no-docker-restart        Docker nach daemon.json-Änderung nicht neu starten
  -h, --help                 Diese Hilfe anzeigen
EOF
}

parse_args() {
    while (( $# > 0 )); do
        case "$1" in
            --pro-token)
                [[ $# -ge 2 ]] || { echo "Fehlender Wert für $1" >&2; exit 1; }
                UBUNTU_PRO_TOKEN="$2"; shift 2 ;;
            --auto-reboot)
                AUTO_REBOOT="true"; shift ;;
            --reboot-time)
                [[ $# -ge 2 ]] || { echo "Fehlender Wert für $1" >&2; exit 1; }
                REBOOT_TIME="$2"; shift 2 ;;
            --journal-max)
                [[ $# -ge 2 ]] || { echo "Fehlender Wert für $1" >&2; exit 1; }
                JOURNAL_MAX_USE="$2"; shift 2 ;;
            --journal-retention)
                [[ $# -ge 2 ]] || { echo "Fehlender Wert für $1" >&2; exit 1; }
                JOURNAL_RETENTION="$2"; shift 2 ;;
            --vacuum-time)
                [[ $# -ge 2 ]] || { echo "Fehlender Wert für $1" >&2; exit 1; }
                JOURNAL_VACUUM_TIME="$2"; shift 2 ;;
            --vacuum-size)
                [[ $# -ge 2 ]] || { echo "Fehlender Wert für $1" >&2; exit 1; }
                JOURNAL_VACUUM_SIZE="$2"; shift 2 ;;
            --docker-max-size)
                [[ $# -ge 2 ]] || { echo "Fehlender Wert für $1" >&2; exit 1; }
                DOCKER_LOG_MAX_SIZE="$2"; shift 2 ;;
            --docker-max-file)
                [[ $# -ge 2 ]] || { echo "Fehlender Wert für $1" >&2; exit 1; }
                DOCKER_LOG_MAX_FILE="$2"; shift 2 ;;
            --no-docker-log)
                DOCKER_LOG_ROTATE="false"; shift ;;
            --no-docker-restart)
                DOCKER_RESTART_ON_CHANGE="false"; shift ;;
            -h|--help)
                usage; exit 0 ;;
            *)
                echo "Unbekannte Option: $1 (Hilfe mit --help)" >&2
                exit 1 ;;
        esac
    done
}

validate_bool() {
    local name="$1"
    local val="$2"
    if [[ "$val" != "true" && "$val" != "false" ]]; then
        echo "Ungültiger Wert für ${name}: '${val}' (erlaubt: true oder false)" >&2
        exit 1
    fi
}

parse_args "$@"

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    echo "Bitte als root oder mit sudo ausführen." >&2
    exit 1
fi

validate_bool "AUTO_REBOOT" "$AUTO_REBOOT"
validate_bool "DOCKER_LOG_ROTATE" "$DOCKER_LOG_ROTATE"
validate_bool "DOCKER_RESTART_ON_CHANGE" "$DOCKER_RESTART_ON_CHANGE"

if [[ ! -r /etc/os-release ]]; then
    echo "Fehler: /etc/os-release nicht gefunden." >&2
    exit 1
fi

# shellcheck source=/dev/null
source /etc/os-release

# --- Lock-Warteschleifen ---
wait_for_apt() {
    local waited=0
    local max_wait=180

    while true; do
        local busy=false

        if command -v systemctl >/dev/null 2>&1; then
            if systemctl is-active --quiet apt-daily.service 2>/dev/null || \
               systemctl is-active --quiet apt-daily-upgrade.service 2>/dev/null; then
                busy=true
            fi
        fi

        if command -v fuser >/dev/null 2>&1; then
            if fuser /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock \
                     /var/lib/apt/lists/lock /var/cache/apt/archives/lock >/dev/null 2>&1; then
                busy=true
            fi
        elif pgrep -x 'apt|apt-get|dpkg|unattended-upgr' >/dev/null 2>&1; then
            busy=true
        fi

        $busy || break

        if (( waited == 0 )); then
            log "APT/DPKG ist gerade gesperrt – warte auf laufenden Hintergrundprozess..."
        fi
        if (( waited >= max_wait )); then
            echo "Timeout: APT-Lock nach ${max_wait}s noch aktiv." >&2
            exit 1
        fi
        sleep 3
        waited=$((waited + 3))
    done
}

wait_for_dnf() {
    local waited=0
    local max_wait=180

    command -v systemctl >/dev/null 2>&1 || return 0

    while systemctl is-active --quiet dnf-automatic.service 2>/dev/null || \
          systemctl is-active --quiet dnf5-automatic.service 2>/dev/null; do
        if (( waited == 0 )); then
            log "DNF-Automatic läuft gerade – warte auf Abschluss..."
        fi
        if (( waited >= max_wait )); then
            echo "Timeout: DNF-Automatic nach ${max_wait}s noch aktiv." >&2
            exit 1
        fi
        sleep 3
        waited=$((waited + 3))
    done
}

# --- Ubuntu / Debian ---
setup_debian_ubuntu() {
    export DEBIAN_FRONTEND=noninteractive
    local apt_opts=(-o DPkg::Lock::Timeout=120)

    if [[ "${ID:-}" == "ubuntu" && -n "$UBUNTU_PRO_TOKEN" ]]; then
        if command -v pro >/dev/null 2>&1; then
            if pro status --format json 2>/dev/null | grep -q '"attached": *true'; then
                log "Ubuntu Pro ist bereits verknüpft."
            else
                log "Verknüpfe Ubuntu Pro..."
                pro attach "$UBUNTU_PRO_TOKEN"
            fi
        else
            log "Hinweis: 'pro'-CLI nicht gefunden – Ubuntu Pro wird übersprungen."
        fi
    fi

    log "Aktualisiere Paketlisten & Basis-Pakete..."
    wait_for_apt
    apt-get "${apt_opts[@]}" update

    local base_pkgs=(unattended-upgrades)
    [[ "${ID:-}" == "ubuntu" ]] && base_pkgs+=(update-notifier-common)
    apt-get "${apt_opts[@]}" install -y "${base_pkgs[@]}"

    # Optionale Pakete (auf älteren Releases teils nicht in den Standardquellen)
    apt-get "${apt_opts[@]}" install -y nala 2>/dev/null || true
    apt-get "${apt_opts[@]}" install -y fastfetch 2>/dev/null || true

    log "Schreibe Konfiguration für unattended-upgrades..."
    cat <<'EOF' > /etc/apt/apt.conf.d/20auto-upgrades
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Download-Upgradeable-Packages "1";
APT::Periodic::AutocleanInterval "7";
APT::Periodic::Unattended-Upgrade "1";
EOF

    cat <<EOF > /etc/apt/apt.conf.d/52unattended-upgrades-local
Unattended-Upgrade::Remove-Unused-Kernel-Packages "true";
Unattended-Upgrade::Remove-Unused-Dependencies "true";
Unattended-Upgrade::Automatic-Reboot "${AUTO_REBOOT}";
Unattended-Upgrade::Automatic-Reboot-WithUsers "false";
Unattended-Upgrade::Automatic-Reboot-Time "${REBOOT_TIME}";
EOF

    log "Führe System-Upgrade & Bereinigung aus..."
    wait_for_apt
    if command -v nala >/dev/null 2>&1; then
        nala full-upgrade -y
        nala autopurge -y
        nala clean
    else
        apt-get "${apt_opts[@]}" full-upgrade -y
        apt-get "${apt_opts[@]}" autopurge -y
        apt-get clean
    fi

    # Timer erst NACH dem eigenen Upgrade aktivieren (verhindert Lock-Kollisionen)
    log "Aktiviere Timer für automatische Sicherheitsupdates..."
    if command -v systemctl >/dev/null 2>&1; then
        systemctl enable --now apt-daily.timer apt-daily-upgrade.timer
    fi
}

# --- AlmaLinux / Rocky Linux / RHEL / Fedora ---
configure_dnf4_automatic() {
    local reboot_mode="$1"

    sed -i -E \
        -e 's/^#?[[:space:]]*upgrade_type[[:space:]]*=.*/upgrade_type = security/' \
        -e 's/^#?[[:space:]]*apply_updates[[:space:]]*=.*/apply_updates = yes/' \
        /etc/dnf/automatic.conf

    if grep -qE '^#?[[:space:]]*reboot[[:space:]]*=' /etc/dnf/automatic.conf; then
        sed -i -E "s/^#?[[:space:]]*reboot[[:space:]]*=.*/reboot = ${reboot_mode}/" /etc/dnf/automatic.conf
    fi

    if command -v systemctl >/dev/null 2>&1; then
        systemctl enable --now dnf-automatic.timer
    fi
}

setup_rhel_clone() {
    local reboot_mode="never"
    [[ "$AUTO_REBOOT" == "true" ]] && reboot_mode="when-needed"

    wait_for_dnf
    log "Installiere EPEL, dnf-automatic & fastfetch..."
    dnf install -y epel-release 2>/dev/null || true
    dnf install -y dnf-automatic
    dnf install -y fastfetch 2>/dev/null || true

    log "Führe System-Upgrade & Bereinigung aus..."
    dnf upgrade -y
    dnf autoremove -y
    dnf clean all

    log "Konfiguriere automatische Sicherheitsupdates (dnf-automatic)..."
    configure_dnf4_automatic "$reboot_mode"
}

setup_fedora() {
    local reboot_mode="never"
    [[ "$AUTO_REBOOT" == "true" ]] && reboot_mode="when-needed"

    wait_for_dnf
    if command -v dnf5 >/dev/null 2>&1 && [[ "$(readlink -f "$(command -v dnf)")" == *dnf5 ]]; then
        log "Fedora mit DNF 5 erkannt – installiere Pakete & führe Upgrade aus..."
        dnf install -y dnf5-plugin-automatic
        dnf install -y fastfetch 2>/dev/null || true

        dnf upgrade -y
        dnf autoremove -y
        dnf clean all

        log "Konfiguriere automatische Sicherheitsupdates (dnf5-automatic)..."
        mkdir -p /etc/dnf/automatic.conf.d
        cat <<EOF > /etc/dnf/automatic.conf.d/99-local.conf
[commands]
upgrade_type = security
apply_updates = yes
reboot = ${reboot_mode}
EOF
        if command -v systemctl >/dev/null 2>&1; then
            systemctl enable --now dnf5-automatic.timer
        fi
    else
        log "Fedora mit DNF 4 erkannt – installiere Pakete & führe Upgrade aus..."
        dnf install -y dnf-automatic
        dnf install -y fastfetch 2>/dev/null || true

        dnf upgrade -y
        dnf autoremove -y
        dnf clean all

        log "Konfiguriere automatische Sicherheitsupdates (dnf-automatic)..."
        configure_dnf4_automatic "$reboot_mode"
    fi
}

# --- Dauerhafte systemd-journald-Limits ---
configure_journald() {
    command -v journalctl >/dev/null 2>&1 || return 0

    local cfg_dir="/etc/systemd/journald.conf.d"
    local cfg="${cfg_dir}/99-limits.conf"
    local tmp
    tmp="$(mktemp)"
    TMP_FILES+=("$tmp")

    cat <<EOF > "$tmp"
[Journal]
SystemMaxUse=${JOURNAL_MAX_USE}
SystemMaxFileSize=${JOURNAL_MAX_FILE}
MaxRetentionSec=${JOURNAL_RETENTION}
RuntimeMaxUse=${JOURNAL_MAX_USE}
EOF

    mkdir -p "$cfg_dir"
    if [[ ! -f "$cfg" ]] || ! cmp -s "$cfg" "$tmp"; then
        log "Setze dauerhafte systemd-journald-Limits (${JOURNAL_MAX_USE} / ${JOURNAL_RETENTION})..."
        install -m 0644 "$tmp" "$cfg"
        if command -v systemctl >/dev/null 2>&1; then
            systemctl restart systemd-journald
        fi
    else
        log "systemd-journald-Limits sind bereits aktuell."
    fi

    log "Bereinige archivierte Journal-Logs..."
    journalctl --vacuum-time="$JOURNAL_VACUUM_TIME" --vacuum-size="$JOURNAL_VACUUM_SIZE"
}

# --- Docker-Log-Rotation in /etc/docker/daemon.json ---
configure_docker_logging() {
    [[ "$DOCKER_LOG_ROTATE" == "true" ]] || return 0
    command -v docker >/dev/null 2>&1 || return 0

    local cfg="/etc/docker/daemon.json"
    local tmp
    tmp="$(mktemp)"
    TMP_FILES+=("$tmp")

    mkdir -p /etc/docker

    if [[ ! -s "$cfg" ]]; then
        cat <<EOF > "$tmp"
{
  "log-driver": "json-file",
  "log-opts": {
    "max-size": "${DOCKER_LOG_MAX_SIZE}",
    "max-file": "${DOCKER_LOG_MAX_FILE}"
  }
}
EOF
    elif command -v python3 >/dev/null 2>&1; then
        python3 - "$cfg" "$tmp" "$DOCKER_LOG_MAX_SIZE" "$DOCKER_LOG_MAX_FILE" <<'PY'
import json
import shutil
import sys

cfg_path, tmp_path, max_size, max_file = sys.argv[1:5]
with open(cfg_path, "r", encoding="utf-8") as f:
    data = json.load(f)

if not isinstance(data, dict):
    raise SystemExit(f"{cfg_path} enthält kein gültiges JSON-Objekt.")

driver = data.get("log-driver", "json-file")
if driver != "json-file":
    shutil.copyfile(cfg_path, tmp_path)
    sys.exit(0)

changed = False
if data.get("log-driver") != "json-file":
    data["log-driver"] = "json-file"
    changed = True

opts = data.get("log-opts")
if not isinstance(opts, dict):
    opts = {}
    changed = True

if opts.get("max-size") != max_size:
    opts["max-size"] = max_size
    changed = True
if opts.get("max-file") != max_file:
    opts["max-file"] = max_file
    changed = True

data["log-opts"] = opts

if changed:
    with open(tmp_path, "w", encoding="utf-8") as f:
        json.dump(data, f, indent=2)
        f.write("\n")
else:
    shutil.copyfile(cfg_path, tmp_path)
PY
    elif command -v jq >/dev/null 2>&1; then
        if jq -e --arg sz "$DOCKER_LOG_MAX_SIZE" --arg mf "$DOCKER_LOG_MAX_FILE" '
            (.["log-driver"] // "json-file") != "json-file" or
            (.["log-driver"] == "json-file" and .["log-opts"]["max-size"] == $sz and .["log-opts"]["max-file"] == $mf)
        ' "$cfg" >/dev/null 2>&1; then
            cp "$cfg" "$tmp"
        else
            jq --arg sz "$DOCKER_LOG_MAX_SIZE" --arg mf "$DOCKER_LOG_MAX_FILE" '
                .["log-driver"] = "json-file" |
                .["log-opts"] = (.["log-opts"] // {}) |
                .["log-opts"]["max-size"] = $sz |
                .["log-opts"]["max-file"] = $mf
            ' "$cfg" > "$tmp"
        fi
    else
        log "Hinweis: Weder python3 noch jq installiert – bestehende ${cfg} wird übersprungen."
        return 0
    fi

    if [[ ! -f "$cfg" ]] || ! cmp -s "$cfg" "$tmp"; then
        log "Konfiguriere Docker-Log-Rotation (${DOCKER_LOG_MAX_SIZE} x ${DOCKER_LOG_MAX_FILE}) in ${cfg}..."
        [[ -f "$cfg" ]] && cp -a "$cfg" "${cfg}.bak"
        install -m 0644 "$tmp" "$cfg"

        if [[ "$DOCKER_RESTART_ON_CHANGE" == "true" ]] && command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet docker; then
            log "Starte Docker-Daemon neu, um die neue Log-Rotation zu aktivieren..."
            systemctl restart docker
        else
            log "Hinweis: Docker-Daemon später einmal neu starten, damit die Log-Rotation greift."
        fi
    else
        log "Docker-Log-Rotation in ${cfg} ist bereits aktuell."
    fi
}

# --- Reboot-Hinweis am Ende ---
check_reboot_required() {
    if [[ -f /var/run/reboot-required ]]; then
        log "Hinweis: Ein System-Neustart ist erforderlich (z. B. nach Kernel-Update)."
    elif command -v needs-restarting >/dev/null 2>&1; then
        if ! needs-restarting -r >/dev/null 2>&1; then
            log "Hinweis: Ein System-Neustart ist erforderlich (needs-restarting)."
        fi
    fi
}

# --- Ablauf ---
log "Erkanntes System: ${PRETTY_NAME:-$ID}"

case "${ID:-}" in
    ubuntu|debian)
        setup_debian_ubuntu
        ;;
    almalinux|rocky|rhel)
        setup_rhel_clone
        ;;
    fedora)
        setup_fedora
        ;;
    *)
        echo "Nicht unterstützte Distribution: ${PRETTY_NAME:-unbekannt} (ID=${ID:-leer})" >&2
        exit 1
        ;;
esac

configure_journald
configure_docker_logging
check_reboot_required

log "Fertig."
