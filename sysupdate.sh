#!/usr/bin/env bash
set -Eeuo pipefail

# Vollständigen PATH sicherstellen (z. B. bei minimalem Debian oder 'su' ohne '-')
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

# ==============================================================================
# sysupdate.sh - Universelles, idempotentes Linux-Update- & Wartungsskript
# Unterstützt: Ubuntu, Debian, AlmaLinux, Rocky Linux, RHEL, CentOS, Oracle,
#              Fedora sowie APT-/DNF-basierte Derivate (via ID_LIKE)
# ==============================================================================

# --- Standard-Konfiguration (per Env-Variable oder CLI-Flag überschreibbar) ---
UBUNTU_PRO_TOKEN="${UBUNTU_PRO_TOKEN:-}"
AUTO_REBOOT="${AUTO_REBOOT:-false}"                           # true = automatischer Neustart erlaubt, false = deaktiviert
REBOOT_TIME="${REBOOT_TIME:-04:00}"                           # HH:MM oder "now" (Ubuntu/Debian)

JOURNAL_MAX_USE="${JOURNAL_MAX_USE:-50M}"                     # Dauerhaftes Journal-Limit (z. B. 50M, 1G)
JOURNAL_MAX_FILE="${JOURNAL_MAX_FILE:-}"                      # Leer = systemd-Automatik (1/8 von MaxUse)
JOURNAL_RETENTION="${JOURNAL_RETENTION:-7day}"                # Max. Aufbewahrungsdauer (z. B. 7day, 2w)
JOURNAL_VACUUM_TIME="${JOURNAL_VACUUM_TIME:-7d}"              # Sofortige Bereinigung nach Alter (z. B. 7d, 1d)
JOURNAL_VACUUM_SIZE="${JOURNAL_VACUUM_SIZE:-50M}"             # Sofortige Bereinigung nach Größe (z. B. 50M, 1M)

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
trap 'rc=$?; printf "\n[%s] ==> FEHLER (Exit %d) in %s() Zeile %s: %s\n" "$(date "+%Y-%m-%d %H:%M:%S")" "$rc" "${FUNCNAME[0]:-main}" "$LINENO" "$BASH_COMMAND" >&2' ERR

log() {
    printf '\n[%s] ==> %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1"
}

warn() {
    printf '\n[%s] ==> WARNUNG: %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1" >&2
}

has_systemd() {
    command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]
}

restore_selinux_context() {
    if command -v restorecon >/dev/null 2>&1; then
        restorecon "$1" 2>/dev/null || true
    fi
}

files_equal() {
    local f1="$1"
    local f2="$2"
    [[ -f "$f1" && -f "$f2" ]] || return 1

    if command -v cmp >/dev/null 2>&1; then
        cmp -s "$f1" "$f2"
    elif command -v sha256sum >/dev/null 2>&1; then
        local h1 h2
        h1="$(sha256sum "$f1" | cut -d' ' -f1)"
        h2="$(sha256sum "$f2" | cut -d' ' -f1)"
        [[ -n "$h1" && "$h1" == "$h2" ]]
    elif command -v diff >/dev/null 2>&1; then
        diff -q "$f1" "$f2" >/dev/null 2>&1
    else
        return 1
    fi
}

format_pids() {
    local out
    out="$(printf '%s' "$1" | tr -s '[:space:]' ' ')"
    out="${out# }"
    out="${out% }"
    printf '%s' "$out"
}

retry_cmd() {
    local max_attempts="$1"
    local delay="$2"
    shift 2

    local attempt=1
    local rc=0
    while true; do
        if "$@"; then
            return 0
        else
            rc=$?
        fi
        if (( attempt >= max_attempts )); then
            warn "Befehl nach ${max_attempts} Versuchen endgültig fehlgeschlagen (Exit ${rc}): $*"
            return "$rc"
        fi
        warn "Befehl fehlgeschlagen (Exit ${rc}, Versuch ${attempt}/${max_attempts}) – neuer Versuch in ${delay}s..."
        sleep "$delay"
        attempt=$((attempt + 1))
    done
}

acquire_script_lock() {
    command -v flock >/dev/null 2>&1 || return 0
    local lock_file="/run/sysupdate.lock"
    [[ -d /run && -w /run ]] || lock_file="/tmp/sysupdate.lock"
    exec 9>"$lock_file"
    if ! flock -n 9; then
        echo "Fehler: Eine andere Instanz von sysupdate.sh läuft bereits (${lock_file})." >&2
        exit 1
    fi
}

usage() {
    cat <<'EOF'
Verwendung:
  sysupdate.sh [OPTIONEN]
  curl -fsSL <RAW-URL> | sudo bash -s -- [OPTIONEN]

Optionen (akzeptiert '--flag wert' und '--flag=wert'):
  --pro-token <TOKEN>         Ubuntu-Pro-Token für 'pro attach' (installiert ubuntu-pro-client bei Bedarf)
  --auto-reboot               Automatischen Neustart nach Kernel-Updates aktivieren
  --reboot-time <HH:MM|now>   Neustart-Uhrzeit für Ubuntu/Debian (Standard: 04:00)
  --journal-max <GRÖSSE>      Dauerhaftes Journal-Limit, z. B. 50M, 1G (Standard: 50M)
  --journal-max-file <GRÖSSE> Max. Größe je Journal-Datei (Standard: systemd-Automatik)
  --journal-retention <ZEIT>  Aufbewahrungsdauer, z. B. 7day, 2w (Standard: 7day)
  --vacuum-time <ZEIT>        Sofortiges journalctl --vacuum-time (Standard: 7d)
  --vacuum-size <GRÖSSE>      Sofortiges journalctl --vacuum-size (Standard: 50M)
  --docker-max-size <GRÖSSE>  Max. Größe pro Docker-Logdatei (Standard: 10m)
  --docker-max-file <ANZAHL>  Anzahl rotierter Docker-Logdateien (Standard: 3)
  --no-docker-log             Docker-Log-Rotation überspringen
  --no-docker-restart         Docker nach daemon.json-Änderung nicht neu starten
  -h, --help                  Diese Hilfe anzeigen
EOF
}

parse_args() {
    local opt has_eq eq_val val shift_n
    while (( $# > 0 )); do
        opt="$1"
        has_eq=false
        eq_val=""
        if [[ "$opt" == --*=* ]]; then
            eq_val="${opt#*=}"
            opt="${opt%%=*}"
            has_eq=true
        fi

        case "$opt" in
            --pro-token|--reboot-time|--journal-max|--journal-max-file|--journal-retention|--vacuum-time|--vacuum-size|--docker-max-size|--docker-max-file)
                if [[ "$has_eq" == "true" ]]; then
                    val="$eq_val"
                    shift_n=1
                elif (( $# >= 2 )); then
                    val="$2"
                    shift_n=2
                else
                    echo "Fehlender Wert für ${opt}" >&2
                    exit 1
                fi
                case "$opt" in
                    --pro-token)         UBUNTU_PRO_TOKEN="$val" ;;
                    --reboot-time)       REBOOT_TIME="$val" ;;
                    --journal-max)       JOURNAL_MAX_USE="$val" ;;
                    --journal-max-file)  JOURNAL_MAX_FILE="$val" ;;
                    --journal-retention) JOURNAL_RETENTION="$val" ;;
                    --vacuum-time)       JOURNAL_VACUUM_TIME="$val" ;;
                    --vacuum-size)       JOURNAL_VACUUM_SIZE="$val" ;;
                    --docker-max-size)   DOCKER_LOG_MAX_SIZE="$val" ;;
                    --docker-max-file)   DOCKER_LOG_MAX_FILE="$val" ;;
                esac
                shift "$shift_n"
                ;;
            --auto-reboot)
                [[ "$has_eq" == "false" ]] || { echo "${opt} akzeptiert keinen Wert." >&2; exit 1; }
                AUTO_REBOOT="true"; shift ;;
            --no-docker-log)
                [[ "$has_eq" == "false" ]] || { echo "${opt} akzeptiert keinen Wert." >&2; exit 1; }
                DOCKER_LOG_ROTATE="false"; shift ;;
            --no-docker-restart)
                [[ "$has_eq" == "false" ]] || { echo "${opt} akzeptiert keinen Wert." >&2; exit 1; }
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

validate_journal_size() {
    local name="$1"
    local val="$2"
    if [[ ! "$val" =~ ^[1-9][0-9]*[BKMGTPE]?$ ]]; then
        echo "Ungültiger Wert für ${name}: '${val}' (erlaubt: positive Zahl mit optionalem Suffix B/K/M/G/T/P/E, z. B. 50M)" >&2
        exit 1
    fi
}

validate_journal_time() {
    local name="$1"
    local val="$2"
    if [[ ! "$val" =~ ^[1-9][0-9]*(s|sec|second|seconds|m|min|minute|minutes|h|hr|hour|hours|d|day|days|w|week|weeks|month|months|y|year|years)$ ]]; then
        echo "Ungültiger Wert für ${name}: '${val}' (z. B. 1d, 7day, 2w, 12h)" >&2
        exit 1
    fi
}

validate_inputs() {
    validate_bool "AUTO_REBOOT" "$AUTO_REBOOT"
    validate_bool "DOCKER_LOG_ROTATE" "$DOCKER_LOG_ROTATE"
    validate_bool "DOCKER_RESTART_ON_CHANGE" "$DOCKER_RESTART_ON_CHANGE"

    if [[ ! "$REBOOT_TIME" =~ ^(([01][0-9]|2[0-3]):[0-5][0-9]|now)$ ]]; then
        echo "Ungültige REBOOT_TIME: '${REBOOT_TIME}' (erlaubt: HH:MM oder now)" >&2
        exit 1
    fi
    if [[ ! "$DOCKER_LOG_MAX_SIZE" =~ ^[1-9][0-9]*[kmgKMG]?$ ]]; then
        echo "Ungültige DOCKER_LOG_MAX_SIZE: '${DOCKER_LOG_MAX_SIZE}' (z. B. 10m)" >&2
        exit 1
    fi
    if [[ ! "$DOCKER_LOG_MAX_FILE" =~ ^[1-9][0-9]*$ ]]; then
        echo "Ungültige DOCKER_LOG_MAX_FILE: '${DOCKER_LOG_MAX_FILE}' (positive Ganzzahl)" >&2
        exit 1
    fi

    validate_journal_size "JOURNAL_MAX_USE" "$JOURNAL_MAX_USE"
    validate_journal_size "JOURNAL_VACUUM_SIZE" "$JOURNAL_VACUUM_SIZE"
    if [[ -n "$JOURNAL_MAX_FILE" ]]; then
        validate_journal_size "JOURNAL_MAX_FILE" "$JOURNAL_MAX_FILE"
    fi
    validate_journal_time "JOURNAL_RETENTION" "$JOURNAL_RETENTION"
    validate_journal_time "JOURNAL_VACUUM_TIME" "$JOURNAL_VACUUM_TIME"
}

parse_args "$@"
validate_inputs

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    echo "Bitte als root oder mit sudo ausführen." >&2
    exit 1
fi

acquire_script_lock

if [[ ! -r /etc/os-release ]]; then
    echo "Fehler: /etc/os-release nicht gefunden." >&2
    exit 1
fi

# shellcheck source=/dev/null
source /etc/os-release

# --- Distributions-Erkennung (ID + ID_LIKE-Fallback) ---
detect_distro_family() {
    local id_lower="${ID:-}"
    id_lower="${id_lower,,}"
    local id_like_lower="${ID_LIKE:-}"
    id_like_lower="${id_like_lower,,}"

    case "$id_lower" in
        ubuntu|debian)
            echo "apt"
            return 0
            ;;
        almalinux|rocky|rhel|centos|ol|fedora)
            echo "dnf"
            return 0
            ;;
    esac

    if [[ -n "$id_like_lower" ]]; then
        local id_like_tokens=()
        read -r -a id_like_tokens <<< "$id_like_lower" || true

        local token
        for token in "${id_like_tokens[@]}"; do
            case "$token" in
                ubuntu|debian)
                    if command -v apt-get >/dev/null 2>&1; then
                        echo "apt"
                        return 0
                    fi
                    ;;
                rhel|fedora|centos)
                    if command -v dnf >/dev/null 2>&1; then
                        echo "dnf"
                        return 0
                    fi
                    ;;
            esac
        done
    fi

    return 1
}

# --- Lock-Warteschleifen (ohne Fehlalarm auf unattended-upgrade-shutdown / rpm-Abfragen) ---
wait_for_apt() {
    local waited=0
    local max_wait=180

    while true; do
        local reason=""
        local raw_pids=""
        local pids=""

        if has_systemd; then
            if systemctl is-active --quiet apt-daily.service 2>/dev/null; then
                reason="apt-daily.service"
            elif systemctl is-active --quiet apt-daily-upgrade.service 2>/dev/null; then
                reason="apt-daily-upgrade.service"
            fi
        fi

        if [[ -z "$reason" ]] && command -v fuser >/dev/null 2>&1; then
            raw_pids="$(fuser /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock \
                              /var/lib/apt/lists/lock /var/cache/apt/archives/lock 2>/dev/null || true)"
            pids="$(format_pids "$raw_pids")"
            if [[ -n "$pids" ]]; then
                reason="Lock-Datei belegt durch PID ${pids}"
            fi
        fi

        if [[ -z "$reason" ]] && command -v pgrep >/dev/null 2>&1; then
            raw_pids="$(pgrep -x '(apt|apt-get|dpkg|nala)' 2>/dev/null || true)"
            pids="$(format_pids "$raw_pids")"
            if [[ -z "$pids" ]]; then
                # Trifft nur echte unattended-upgrade-Läufe, niemals unattended-upgrade-shutdown
                raw_pids="$(pgrep -f '(^|[[:space:]])(/usr/bin/)?[u]nattended-upgrade([[:space:]]|$)' 2>/dev/null || true)"
                pids="$(format_pids "$raw_pids")"
            fi
            if [[ -n "$pids" ]]; then
                reason="laufender Paketmanager-Prozess (PID ${pids})"
            fi
        fi

        if [[ -z "$reason" ]]; then
            break
        fi

        if (( waited >= max_wait )); then
            echo "Timeout: APT-Lock nach ${max_wait}s noch aktiv (${reason})." >&2
            exit 1
        fi
        if (( waited == 0 || waited % 15 == 0 )); then
            log "APT/DPKG ist gerade gesperrt (${reason}) – warte (${waited}/${max_wait}s)..."
        fi
        sleep 3
        waited=$((waited + 3))
    done
}

wait_for_dnf() {
    local waited=0
    local max_wait=180

    while true; do
        local reason=""
        local raw_pids=""
        local pids=""

        if has_systemd; then
            if systemctl is-active --quiet dnf-automatic.service 2>/dev/null; then
                reason="dnf-automatic.service"
            elif systemctl is-active --quiet dnf5-automatic.service 2>/dev/null; then
                reason="dnf5-automatic.service"
            fi
        fi

        if [[ -z "$reason" ]] && command -v fuser >/dev/null 2>&1; then
            raw_pids="$(fuser /var/lib/rpm/.rpm.lock /run/dnf/rpm.lock \
                              /var/cache/dnf/metadata_lock.pid 2>/dev/null || true)"
            pids="$(format_pids "$raw_pids")"
            if [[ -n "$pids" ]]; then
                reason="Lock-Datei belegt durch PID ${pids}"
            fi
        fi

        if [[ -z "$reason" ]] && command -v pgrep >/dev/null 2>&1; then
            # Bewusst ohne 'rpm', damit lesende Monitoring-Abfragen (z. B. rpm -qa) nicht blockieren
            raw_pids="$(pgrep -x '(dnf|dnf-3|dnf5|dnf-automatic|yum)' 2>/dev/null || true)"
            pids="$(format_pids "$raw_pids")"
            if [[ -n "$pids" ]]; then
                reason="laufender Paketmanager-Prozess (PID ${pids})"
            fi
        fi

        if [[ -z "$reason" ]]; then
            break
        fi

        if (( waited >= max_wait )); then
            echo "Timeout: DNF/RPM-Lock nach ${max_wait}s noch aktiv (${reason})." >&2
            exit 1
        fi
        if (( waited == 0 || waited % 15 == 0 )); then
            log "DNF/RPM ist gerade gesperrt (${reason}) – warte (${waited}/${max_wait}s)..."
        fi
        sleep 3
        waited=$((waited + 3))
    done
}

# --- Hilfsfunktionen für APT (immer mit LC_ALL=C gegen Locale-Probleme) ---
apt_pkg_installed() {
    local status
    status="$(LC_ALL=C dpkg-query -W -f='${Status}' "$1" 2>/dev/null || true)"
    [[ "$status" == "install ok installed" ]]
}

apt_pkg_available() {
    local policy
    policy="$(LC_ALL=C apt-cache policy "$1" 2>/dev/null || true)"
    [[ "$policy" =~ Candidate:[[:space:]]+([^[:space:]]+) ]] && [[ "${BASH_REMATCH[1]}" != "(none)" ]]
}

# Rückgabewerte: 0 = bereits aktiv oder Fehler gewarnt, 2 = pro-CLI fehlt, 3 = frisch verknüpft
try_attach_ubuntu_pro() {
    local pro_bin=""
    if command -v pro >/dev/null 2>&1; then
        pro_bin="pro"
    elif command -v ua >/dev/null 2>&1; then
        pro_bin="ua"
    else
        return 2
    fi

    local pro_json
    pro_json="$(LC_ALL=C "$pro_bin" status --format json 2>/dev/null || true)"
    if [[ "$pro_json" =~ \"attached\":[[:space:]]*true ]]; then
        log "Ubuntu Pro ist bereits verknüpft."
        return 0
    fi

    log "Verknüpfe Ubuntu Pro..."
    if "$pro_bin" attach "$UBUNTU_PRO_TOKEN" </dev/null; then
        return 3
    else
        warn "'${pro_bin} attach' fehlgeschlagen (z. B. Token-Limit, Netzwerk oder Non-LTS) – fahre mit regulärem Update fort."
        return 0
    fi
}

fix_known_broken_apt_repos() {
    [[ "${ID:-}" == "ubuntu" ]] || return 0

    local f changed="false"
    for f in /etc/apt/sources.list.d/*crowdsec*.list; do
        [[ -f "$f" ]] || continue
        if grep -qE 'packagecloud\.io/crowdsec/crowdsec/ubuntu/?[[:space:]]+resolute[[:space:]]+main' "$f"; then
            log "Bekanntes 404-CrowdSec-Repo in ${f} erkannt – stelle auf 'any'-Repo um..."
            mkdir -p /var/backups
            cp -a "$f" "/var/backups/$(basename "$f").bak.$(date '+%Y%m%d-%H%M%S')"
            sed -i -E 's|(packagecloud\.io/crowdsec/crowdsec/)ubuntu/?[[:space:]]+resolute[[:space:]]+main|\1any any main|g' "$f"
            changed="true"
        fi
    done

    if [[ "$changed" == "true" && ! -f /etc/apt/preferences.d/crowdsec ]]; then
        log "Setze APT-Pinning für CrowdSec (/etc/apt/preferences.d/crowdsec) gegen Ubuntu ESM..."
        mkdir -p /etc/apt/preferences.d
        cat <<'EOF' > /etc/apt/preferences.d/crowdsec
Package: crowdsec*
Pin: origin "packagecloud.io"
Pin-Priority: 900
EOF
    fi
}

# --- Ubuntu / Debian & Derivate ---
setup_debian_ubuntu() {
    export DEBIAN_FRONTEND=noninteractive
    export NEEDRESTART_MODE=a
    export UCF_FORCE_CONFOLD=1

    local apt_opts=(
        -o Acquire::Retries=3
        -o DPkg::Lock::Timeout=120
        -o Dpkg::Options::=--force-confdef
        -o Dpkg::Options::=--force-confold
    )

    # 1. Bekannte defekte Repos bereinigen und auf freie Locks warten (vor pro attach & apt)
    fix_known_broken_apt_repos

    log "Prüfe Paketstatus & aktualisiere Paketlisten..."
    wait_for_apt

    if [[ -n "$(LC_ALL=C dpkg --audit 2>/dev/null || true)" ]]; then
        log "Unvollständige Paketkonfiguration erkannt – führe 'dpkg --configure -a' aus..."
        dpkg --configure -a --force-confdef --force-confold </dev/null
    fi

    # 2. Ubuntu Pro verknüpfen (falls CLI schon vorhanden)
    local need_pro_install="false"
    local pro_rc=0
    if [[ "${ID:-}" == "ubuntu" && -n "$UBUNTU_PRO_TOKEN" ]]; then
        pro_rc=0
        try_attach_ubuntu_pro || pro_rc=$?
        if (( pro_rc == 2 )); then
            need_pro_install="true"
            log "'pro'-CLI nicht gefunden – ubuntu-pro-client wird automatisch nachinstalliert."
        elif (( pro_rc == 3 )); then
            wait_for_apt
        fi
    fi

    retry_cmd 3 5 apt-get "${apt_opts[@]}" update </dev/null

    local pkgs_to_install=()
    local required_pkgs=(unattended-upgrades)
    if [[ "${ID:-}" == "ubuntu" ]]; then
        required_pkgs+=(update-notifier-common)
    fi

    local pkg
    for pkg in "${required_pkgs[@]}"; do
        if ! apt_pkg_installed "$pkg"; then
            pkgs_to_install+=("$pkg")
        fi
    done

    if [[ "$need_pro_install" == "true" ]]; then
        if apt_pkg_available ubuntu-pro-client; then
            pkgs_to_install+=(ubuntu-pro-client)
        elif apt_pkg_available ubuntu-advantage-tools; then
            pkgs_to_install+=(ubuntu-advantage-tools)
        else
            warn "Weder ubuntu-pro-client noch ubuntu-advantage-tools in den Quellen gefunden – Ubuntu Pro wird übersprungen."
            need_pro_install="false"
        fi
    fi

    for pkg in nala fastfetch; do
        if ! apt_pkg_installed "$pkg" && apt_pkg_available "$pkg"; then
            pkgs_to_install+=("$pkg")
        fi
    done

    if (( ${#pkgs_to_install[@]} > 0 )); then
        log "Installiere fehlende Pakete: ${pkgs_to_install[*]}"
        retry_cmd 3 5 apt-get "${apt_opts[@]}" install -y "${pkgs_to_install[@]}" </dev/null
    fi

    # 3. Falls ubuntu-pro-client gerade nachinstalliert wurde: jetzt verknüpfen & ESM-Quellen laden
    if [[ "$need_pro_install" == "true" ]]; then
        wait_for_apt
        pro_rc=0
        try_attach_ubuntu_pro || pro_rc=$?
        if (( pro_rc == 3 )); then
            log "Ubuntu Pro wurde verknüpft – aktualisiere Paketlisten für ESM-Quellen..."
            wait_for_apt
            retry_cmd 3 5 apt-get "${apt_opts[@]}" update </dev/null
        elif (( pro_rc == 2 )); then
            warn "'pro'-CLI auch nach Installation nicht im PATH gefunden."
        fi
    fi

    log "Schreibe Konfiguration für unattended-upgrades..."
    cat <<'EOF' > /etc/apt/apt.conf.d/20auto-upgrades
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Download-Upgradeable-Packages "1";
APT::Periodic::AutocleanInterval "7";
APT::Periodic::Unattended-Upgrade "1";
EOF

    {
        printf 'Unattended-Upgrade::Remove-Unused-Kernel-Packages "true";\n'
        printf 'Unattended-Upgrade::Remove-Unused-Dependencies "true";\n'
        printf 'Unattended-Upgrade::Automatic-Reboot "%s";\n' "$AUTO_REBOOT"
        if [[ "$AUTO_REBOOT" == "true" ]]; then
            printf 'Unattended-Upgrade::Automatic-Reboot-WithUsers "false";\n'
            printf 'Unattended-Upgrade::Automatic-Reboot-Time "%s";\n' "$REBOOT_TIME"
        fi
    } > /etc/apt/apt.conf.d/52unattended-upgrades-local

    log "Führe System-Upgrade & Bereinigung aus..."
    wait_for_apt
    if command -v nala >/dev/null 2>&1; then
        local nala_upgrade_cmd="upgrade"
        if LC_ALL=C NO_COLOR=1 nala full-upgrade --help </dev/null >/dev/null 2>&1; then
            nala_upgrade_cmd="full-upgrade"
        fi

        local nala_help
        nala_help="$(LC_ALL=C NO_COLOR=1 COLUMNS=120 nala "$nala_upgrade_cmd" --help </dev/null 2>&1 || true)"
        local nala_opts=(-y)
        if [[ "$nala_help" == *"--no-update"* || "$nala_help" == *"--[no-]update"* ]]; then
            nala_opts+=(--no-update)
        fi
        if [[ "$nala_help" == *"--option"* ]]; then
            nala_opts+=(
                --option "Acquire::Retries=3"
                --option "DPkg::Lock::Timeout=120"
                --option "Dpkg::Options::=--force-confdef"
                --option "Dpkg::Options::=--force-confold"
            )
        fi

        nala "$nala_upgrade_cmd" "${nala_opts[@]}" </dev/null

        if LC_ALL=C NO_COLOR=1 nala autopurge --help </dev/null >/dev/null 2>&1; then
            local nala_purge_help nala_purge_opts=(-y)
            nala_purge_help="$(LC_ALL=C NO_COLOR=1 COLUMNS=120 nala autopurge --help </dev/null 2>&1 || true)"
            if [[ "$nala_purge_help" == *"--no-update"* || "$nala_purge_help" == *"--[no-]update"* ]]; then
                nala_purge_opts+=(--no-update)
            fi
            if [[ "$nala_purge_help" == *"--option"* ]]; then
                nala_purge_opts+=(--option "DPkg::Lock::Timeout=120")
            fi
            nala autopurge "${nala_purge_opts[@]}" </dev/null
        else
            apt-get "${apt_opts[@]}" autoremove --purge -y </dev/null
        fi
        nala clean </dev/null
    else
        apt-get "${apt_opts[@]}" full-upgrade -y </dev/null
        apt-get "${apt_opts[@]}" autoremove --purge -y </dev/null
        apt-get clean </dev/null
    fi

    # Timer erst NACH dem eigenen Upgrade aktivieren (verhindert Lock-Kollisionen)
    log "Aktiviere Timer für automatische Sicherheitsupdates..."
    if has_systemd; then
        systemctl enable --now apt-daily.timer apt-daily-upgrade.timer
    fi
}

# --- Hilfsfunktionen für DNF ---
is_dnf5() {
    local ver
    ver="$(LC_ALL=C dnf --version 2>/dev/null || true)"
    [[ "$ver" == *"dnf5"* ]]
}

set_dnf_ini_key() {
    local cfg="$1"
    local key="$2"
    local val="$3"
    local insert_if_missing="$4"

    if grep -qE "^[[:space:]]*${key}[[:space:]]*=" "$cfg"; then
        sed -i -E "s|^[[:space:]]*${key}[[:space:]]*=.*|${key} = ${val}|" "$cfg"
        return 0
    fi
    if grep -qE "^[#;][[:space:]]*${key}[[:space:]]*=" "$cfg"; then
        sed -i -E "0,/^[#;][[:space:]]*${key}[[:space:]]*=/s|^[#;][[:space:]]*${key}[[:space:]]*=.*|${key} = ${val}|" "$cfg"
        return 0
    fi
    if [[ "$insert_if_missing" == "true" ]]; then
        sed -i -E "/^\[commands\][[:space:]]*$/a ${key} = ${val}" "$cfg"
        return 0
    fi
    return 1
}

update_dnf_automatic_conf() {
    local cfg="$1"
    local reboot_mode="$2"
    local force_reboot_key="$3"

    if ! grep -qE '^\[commands\][[:space:]]*$' "$cfg"; then
        printf '\n[commands]\n' >> "$cfg"
    fi

    set_dnf_ini_key "$cfg" "upgrade_type" "security" "true"
    set_dnf_ini_key "$cfg" "apply_updates" "yes" "true"

    if ! set_dnf_ini_key "$cfg" "reboot" "$reboot_mode" "$force_reboot_key"; then
        if [[ "$reboot_mode" != "never" ]]; then
            warn "Diese dnf-automatic-Version unterstützt keine 'reboot'-Option in ${cfg} – automatischer Neustart nicht aktiviert."
        fi
    fi

    restore_selinux_context "$cfg"
}

# --- AlmaLinux / Rocky Linux / RHEL / CentOS / Oracle Linux / Fedora ---
setup_dnf_distro() {
    local reboot_mode="never"
    if [[ "$AUTO_REBOOT" == "true" ]]; then
        reboot_mode="when-needed"
    fi

    local dnf5_mode="false"
    if is_dnf5; then
        dnf5_mode="true"
    fi

    wait_for_dnf

    if [[ "${ID:-}" != "fedora" ]]; then
        log "Installiere EPEL (falls verfügbar)..."
        dnf install -y epel-release </dev/null 2>/dev/null || true
    fi

    if [[ "$dnf5_mode" == "true" ]]; then
        log "DNF 5 erkannt – installiere dnf5-plugin-automatic & fastfetch..."
        retry_cmd 3 5 dnf install -y dnf5-plugin-automatic </dev/null
    else
        log "DNF 4 erkannt – installiere dnf-automatic & fastfetch..."
        retry_cmd 3 5 dnf install -y dnf-automatic </dev/null
    fi
    dnf install -y fastfetch </dev/null 2>/dev/null || true

    log "Führe System-Upgrade & Bereinigung aus..."
    retry_cmd 3 5 dnf upgrade -y </dev/null
    dnf autoremove -y </dev/null
    dnf clean all </dev/null

    local cfg="/etc/dnf/automatic.conf"
    if [[ "$dnf5_mode" == "true" ]]; then
        log "Konfiguriere automatische Sicherheitsupdates (dnf5-automatic)..."
        mkdir -p /etc/dnf
        if [[ ! -f "$cfg" ]]; then
            cat <<EOF > "$cfg"
[commands]
upgrade_type = security
apply_updates = yes
reboot = ${reboot_mode}
EOF
            restore_selinux_context "$cfg"
        else
            update_dnf_automatic_conf "$cfg" "$reboot_mode" "true"
        fi
        if has_systemd; then
            systemctl enable --now dnf5-automatic.timer
        fi
    else
        log "Konfiguriere automatische Sicherheitsupdates (dnf-automatic)..."
        if [[ -f "$cfg" ]]; then
            update_dnf_automatic_conf "$cfg" "$reboot_mode" "false"
        else
            warn "${cfg} nicht gefunden – dnf-automatic konnte nicht konfiguriert werden."
        fi
        if has_systemd; then
            systemctl enable --now dnf-automatic.timer
        fi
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
MaxRetentionSec=${JOURNAL_RETENTION}
RuntimeMaxUse=${JOURNAL_MAX_USE}
EOF
    if [[ -n "$JOURNAL_MAX_FILE" ]]; then
        printf 'SystemMaxFileSize=%s\n' "$JOURNAL_MAX_FILE" >> "$tmp"
    fi

    mkdir -p "$cfg_dir"
    if ! files_equal "$cfg" "$tmp"; then
        log "Setze dauerhafte systemd-journald-Limits (${JOURNAL_MAX_USE} / ${JOURNAL_RETENTION})..."
        install -m 0644 "$tmp" "$cfg"
        restore_selinux_context "$cfg"
        if has_systemd; then
            systemctl restart systemd-journald
        fi
    else
        log "systemd-journald-Limits sind bereits aktuell."
    fi

    log "Bereinige Journal-Logs (${JOURNAL_VACUUM_TIME} / ${JOURNAL_VACUUM_SIZE})..."
    journalctl --rotate </dev/null >/dev/null 2>&1 || true
    journalctl --vacuum-time="$JOURNAL_VACUUM_TIME" --vacuum-size="$JOURNAL_VACUUM_SIZE" </dev/null
}

# --- Docker-Log-Rotation in /etc/docker/daemon.json ---
configure_docker_logging() {
    [[ "$DOCKER_LOG_ROTATE" == "true" ]] || return 0

    local dockerd_bin
    dockerd_bin="$(command -v dockerd 2>/dev/null || true)"
    [[ -n "$dockerd_bin" && "$dockerd_bin" != /snap/* ]] || return 0

    local cfg="/etc/docker/daemon.json"
    local tmp
    tmp="$(mktemp)"
    TMP_FILES+=("$tmp")

    mkdir -p /etc/docker

    if [[ ! -f "$cfg" ]] || [[ -z "$(tr -d '[:space:]' < "$cfg")" ]]; then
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
        local py_rc=0
        python3 - "$cfg" "$tmp" "$DOCKER_LOG_MAX_SIZE" "$DOCKER_LOG_MAX_FILE" <<'PY' || py_rc=$?
import json
import shutil
import sys

cfg_path, tmp_path, max_size, max_file = sys.argv[1:5]
try:
    with open(cfg_path, "r", encoding="utf-8") as f:
        data = json.load(f)
except (json.JSONDecodeError, OSError):
    sys.exit(42)

if not isinstance(data, dict):
    sys.exit(42)

driver = data.get("log-driver")
if driver is not None and driver != "json-file":
    shutil.copyfile(cfg_path, tmp_path)
    sys.exit(0)

changed = False
if driver != "json-file":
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
        if (( py_rc == 42 )); then
            warn "${cfg} enthält kein gültiges JSON-Objekt – Docker-Log-Rotation wird übersprungen."
            return 0
        elif (( py_rc != 0 )); then
            return "$py_rc"
        fi
    elif command -v jq >/dev/null 2>&1; then
        if ! jq -e 'type == "object"' "$cfg" >/dev/null 2>&1; then
            warn "${cfg} enthält kein gültiges JSON-Objekt – Docker-Log-Rotation wird übersprungen."
            return 0
        fi
        if jq -e --arg sz "$DOCKER_LOG_MAX_SIZE" --arg mf "$DOCKER_LOG_MAX_FILE" '
            (.["log-driver"] // "json-file") != "json-file" or
            (
                .["log-driver"] == "json-file" and
                (.["log-opts"] | type) == "object" and
                .["log-opts"]["max-size"] == $sz and
                .["log-opts"]["max-file"] == $mf
            )
        ' "$cfg" >/dev/null 2>&1; then
            cp "$cfg" "$tmp"
        else
            jq --arg sz "$DOCKER_LOG_MAX_SIZE" --arg mf "$DOCKER_LOG_MAX_FILE" '
                .["log-driver"] = "json-file" |
                .["log-opts"] = (if (.["log-opts"] | type) == "object" then .["log-opts"] else {} end) |
                .["log-opts"]["max-size"] = $sz |
                .["log-opts"]["max-file"] = $mf
            ' "$cfg" > "$tmp"
        fi
    else
        warn "Weder python3 noch jq installiert – bestehende ${cfg} wird übersprungen."
        return 0
    fi

    if [[ ! -s "$tmp" ]]; then
        warn "Generierte Docker-Konfiguration war leer – ${cfg} bleibt unverändert."
        return 0
    fi

    if ! files_equal "$cfg" "$tmp"; then
        log "Konfiguriere Docker-Log-Rotation (${DOCKER_LOG_MAX_SIZE} x ${DOCKER_LOG_MAX_FILE}) in ${cfg}..."
        local backup_file=""
        if [[ -f "$cfg" ]]; then
            backup_file="${cfg}.bak.$(date '+%Y%m%d-%H%M%S')"
            cp -a "$cfg" "$backup_file"
        fi
        install -m 0644 "$tmp" "$cfg"
        restore_selinux_context "$cfg"

        if [[ "$DOCKER_RESTART_ON_CHANGE" == "true" ]] && has_systemd && systemctl is-active --quiet docker; then
            log "Starte Docker-Daemon neu, um die neue Log-Rotation zu aktivieren..."
            if ! systemctl restart docker; then
                warn "Docker-Neustart fehlgeschlagen!${backup_file:+ Backup liegt unter: ${backup_file}}"
                return 1
            fi
        else
            log "Hinweis: Docker-Daemon später einmal neu starten, damit die Log-Rotation greift."
        fi
    else
        log "Docker-Log-Rotation in ${cfg} ist bereits aktuell."
    fi
}

# --- Reboot-Hinweis am Ende ---
check_deb_kernel_reboot() {
    local running_kernel link target latest_kernel
    running_kernel="$(uname -r)"

    for link in /boot/vmlinuz /vmlinuz; do
        if [[ -L "$link" ]]; then
            target="$(readlink -f "$link" 2>/dev/null || true)"
            if [[ "$target" == */vmlinuz-* ]]; then
                latest_kernel="${target##*/vmlinuz-}"
                if [[ -n "$latest_kernel" && "$latest_kernel" != "$running_kernel" ]]; then
                    log "Hinweis: Ein System-Neustart ist erforderlich (laufender Kernel: ${running_kernel}, neuester Kernel: ${latest_kernel})."
                fi
                return 0
            fi
        fi
    done
}

check_rpm_kernel_reboot() {
    command -v rpm >/dev/null 2>&1 || return 0

    local running_kernel
    running_kernel="$(uname -r)"
    local candidates=(kernel-core kernel)
    if [[ "$running_kernel" == *uek* ]]; then
        candidates=(kernel-uek-core kernel-uek kernel-core kernel)
    fi

    local kpkg pkg_name=""
    for kpkg in "${candidates[@]}"; do
        if rpm -q "$kpkg" >/dev/null 2>&1; then
            pkg_name="$kpkg"
            break
        fi
    done
    [[ -n "$pkg_name" ]] || return 0

    local latest_kernel
    latest_kernel="$(LC_ALL=C rpm -q --qf '%{VERSION}-%{RELEASE}.%{ARCH}\n' "$pkg_name" 2>/dev/null | sort -V | tail -n 1 || true)"
    if [[ -n "$latest_kernel" && "$latest_kernel" != "$running_kernel" ]]; then
        log "Hinweis: Ein System-Neustart ist erforderlich (laufender Kernel: ${running_kernel}, neuester Kernel: ${latest_kernel})."
    fi
}

check_reboot_required() {
    if [[ -f /var/run/reboot-required ]]; then
        log "Hinweis: Ein System-Neustart ist erforderlich."
        if [[ -r /var/run/reboot-required.pkgs ]]; then
            sed 's/^/  - /' /var/run/reboot-required.pkgs
        fi
    elif [[ "$DISTRO_FAMILY" == "apt" ]]; then
        check_deb_kernel_reboot
    elif command -v dnf >/dev/null 2>&1 && is_dnf5; then
        local rc=0
        dnf needs-restarting -r </dev/null >/dev/null 2>&1 || rc=$?
        if (( rc == 1 )); then
            log "Hinweis: Ein System-Neustart ist erforderlich (dnf5 needs-restarting)."
        elif (( rc != 0 )); then
            check_rpm_kernel_reboot
        fi
    elif command -v needs-restarting >/dev/null 2>&1; then
        local rc=0
        needs-restarting -r </dev/null >/dev/null 2>&1 || rc=$?
        if (( rc == 1 )); then
            log "Hinweis: Ein System-Neustart ist erforderlich (needs-restarting)."
        elif (( rc != 0 )); then
            check_rpm_kernel_reboot
        fi
    else
        check_rpm_kernel_reboot
    fi
}

# --- Ablauf ---
log "Erkanntes System: ${PRETTY_NAME:-${ID:-unbekannt}}"

DISTRO_FAMILY=""
if ! DISTRO_FAMILY="$(detect_distro_family)"; then
    echo "Nicht unterstützte Distribution: ${PRETTY_NAME:-unbekannt} (ID=${ID:-leer}, ID_LIKE=${ID_LIKE:-leer})" >&2
    exit 1
fi

case "$DISTRO_FAMILY" in
    apt) setup_debian_ubuntu ;;
    dnf) setup_dnf_distro ;;
esac

configure_journald
configure_docker_logging
check_reboot_required

log "Fertig."
