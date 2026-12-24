#!/usr/bin/env bash
# =============================================================================
#  OpenCanary – Proxmox VE One-Liner Installer (Community-Scripts-Stil)
#  Repo:     https://github.com/HatchetMan111/OpenCanaryServer
#  Upstream: https://github.com/thinkst/opencanary (BSD-3-Clause)
#  Zweck:    Erstellt einen Debian-13-LXC (unprivileged), installiert OpenCanary
#            aus PyPI in ein eigenes venv und betreibt es als systemd-Service.
#            OpenCanary ist ein Multi-Protokoll-Honeypot (Low-Interaction):
#            gefälschte Dienste (FTP, SSH, Telnet, HTTP/HTTPS, MySQL, MSSQL,
#            Redis, RDP, VNC, MongoDB, SIP, NTP, TFTP, Git, HTTP-Proxy) locken
#            Angreifer im Netz und schreiben jedes Ereignis als JSON-Zeile in
#            /var/log/opencanary/opencanary.log. Zusätzlich startet eine
#            schlanke, passwortgeschützte Admin-Web-UI (Port 8081, Login admin
#            + generiertes Passwort) mit Status- und Log-Ansicht.
#  Aufruf (auf dem Proxmox-Host, als root):
#      bash opencanary.sh [Optionen]
#  Nicht-interaktiv (Automation):
#      CTID=150 CPU=1 RAM=1024 DISK=4 UNPRIV=1 BRIDGE=vmbr0 \
#      bash opencanary.sh --non-interactive
# =============================================================================
set -Eeuo pipefail

# ── App-spezifische Konstanten ───────────────────────────────────────────────
APP_NAME="OpenCanary"
APP_SLUG="opencanary"
SERVICE_NAME="opencanary"
SERVICE_USER="opencanary"
ADMIN_SERVICE="opencanary-admin"
ADMIN_DIR="/opt/opencanary/admin"
ADMIN_ENV_FILE="/etc/opencanaryd/admin.env"
ADMIN_USER="admin"
ADMIN_PORT="${ADMIN_PORT:-8081}"
ADMIN_PASSWORD="${ADMIN_PASSWORD:-}"
INSTALL_DIR="/opt/opencanary"
VENV_DIR="/opt/opencanary/venv"
CONFIG_FILE="/etc/opencanaryd/opencanary.conf"
OC_LOG_FILE="/var/log/opencanary/opencanary.log"
UNIT_FILE="/etc/systemd/system/opencanary.service"
REPO_URL="https://github.com/HatchetMan111/OpenCanaryServer"
REPO_BRANCH="main"
REPO_RAW_URL="https://raw.githubusercontent.com/HatchetMan111/OpenCanaryServer/${REPO_BRANCH}"
RAW_URL="${REPO_RAW_URL}/install/${APP_SLUG}.sh"
DEFAULT_OPENCANARY_VERSION="0.9.10"
OPENCANARY_VERSION="${OPENCANARY_VERSION:-}"   # leer = neueste Version von PyPI
HEALTH_BODY_MARKER="Synology"
LOG_FILE="/tmp/${APP_SLUG}-install.log"

# Köder-Ports, die nach dem Start lauschen müssen (Konfiguration: deploy/opencanary.conf)
EXPECTED_TCP_PORTS=(21 22 23 80 443 1433 3306 3389 5900 6379 8080 9418 27017)
EXPECTED_UDP_PORTS=(69 123 5060)

# ── Defaults (per Umgebungsvariable überschreibbar) ──────────────────────────
DEFAULT_CPU=1
DEFAULT_RAM=1024
DEFAULT_DISK=4
DEFAULT_BRIDGE="vmbr0"
DEFAULT_OS="debian"
DEFAULT_OS_VERSION="13"

# ── Zustand ──────────────────────────────────────────────────────────────────
CTID="${CTID:-}"
CPU="${CPU:-$DEFAULT_CPU}"
RAM="${RAM:-$DEFAULT_RAM}"
DISK="${DISK:-$DEFAULT_DISK}"
UNPRIV="${UNPRIV:-1}"
BRIDGE="${BRIDGE:-$DEFAULT_BRIDGE}"
STATIC_IP="${STATIC_IP:-}"              # z. B. 192.168.1.50/24, leer = DHCP
GATEWAY="${GATEWAY:-}"                  # z. B. 192.168.1.1
CT_PASSWORD="${CT_PASSWORD:-}"
STORAGE="${STORAGE:-}"
TEMPLATE_STORAGE="${TEMPLATE_STORAGE:-local}"
TEMPLATE_VOLID=""
CT_IP=""
NON_INTERACTIVE=0
ASSUME_YES=0
ACTION="install"
CURRENT_STAGE="Initialisierung"

# ── Ausgabe ──────────────────────────────────────────────────────────────────
if [[ -t 1 ]]; then
  GN=$'\033[1;32m'; YW=$'\033[1;33m'; RD=$'\033[1;31m'
  BL=$'\033[1;34m'; CL=$'\033[0m'
else
  GN=""; YW=""; RD=""; BL=""; CL=""
fi
msg_info() { printf '%s[INFO]%s %s\n' "$BL" "$CL" "$*"; }
msg_ok()   { printf '%s[ OK ]%s %s\n' "$GN" "$CL" "$*"; }
msg_warn() { printf '%s[WARN]%s %s\n' "$YW" "$CL" "$*"; }
msg_err()  { printf '%s[FAIL]%s %s\n' "$RD" "$CL" "$*" >&2; }

# Vollständige Fehlerkette inkl. Service-/Journal-/Log-Diagnose statt nur der letzten Zeile.
on_error() {
  local exit_code=$1 line=$2 cmd=$3
  trap - ERR
  set +e
  {
    printf '\n==================== FEHLER ====================\n'
    printf 'Exit-Code : %s\n' "$exit_code"
    printf 'Zeile     : %s\n' "$line"
    printf 'Befehl    : %s\n' "$cmd"
    printf 'Phase     : %s\n' "$CURRENT_STAGE"
    printf 'CTID      : %s\n' "${CTID:-<noch nicht gesetzt>}"
    printf '================================================\n'
  } >&2
  if [[ -n "${CTID:-}" ]] && command -v pct >/dev/null 2>&1 && pct status "$CTID" &>/dev/null; then
    {
      printf -- '---- systemctl status %s ----\n' "$SERVICE_NAME"
      pct exec "$CTID" -- systemctl status "$SERVICE_NAME" --no-pager -l 2>&1 | tail -n 20
      printf -- '---- journalctl -u %s -n 100 ----\n' "$SERVICE_NAME"
      pct exec "$CTID" -- journalctl -u "$SERVICE_NAME" -n 100 --no-pager 2>&1 | tail -n 100
      printf -- '---- systemctl status %s ----\n' "$ADMIN_SERVICE"
      pct exec "$CTID" -- systemctl status "$ADMIN_SERVICE" --no-pager -l 2>&1 | tail -n 15
      printf -- '---- journalctl -u %s -n 60 ----\n' "$ADMIN_SERVICE"
      pct exec "$CTID" -- journalctl -u "$ADMIN_SERVICE" -n 60 --no-pager 2>&1 | tail -n 60
      printf -- '---- Lauschende Ports ----\n'
      pct exec "$CTID" -- ss -ltnup 2>&1 | tail -n 40
      printf -- '---- %s (letzte 40 Zeilen) ----\n' "$OC_LOG_FILE"
      pct exec "$CTID" -- tail -n 40 "$OC_LOG_FILE" 2>&1
    } >&2
  fi
  printf 'Tipp: für den vollständigen Bash-Trace (set -x) erneut mit --debug starten.\n' >&2
}
trap 'on_error "$?" "$LINENO" "$BASH_COMMAND"' ERR

usage() {
  cat <<EOF
${APP_NAME}-Installer für Proxmox VE

  bash $0 [Optionen]

Optionen:
  --update            Neueste OpenCanary-Version in bestehenden CT einspielen
  --status            Status, Ports, Köder und Log-Events der Installation anzeigen
  --uninstall         Bestehenden ${APP_NAME}-CT löschen (braucht --yes)
  --yes, -y           Rückfrage bei --uninstall überspringen
  --id <VMID>         Bestehenden Container explizit adressieren
  --debug, -x         Bash-Trace (set -x) für vollständige Fehlersuche
  --non-interactive   Keine Rückfragen, Defaults + Umgebungsvariablen verwenden
  -h, --help          Diese Hilfe

Umgebungsvariablen:
  CTID CPU RAM DISK UNPRIV BRIDGE STATIC_IP GATEWAY STORAGE TEMPLATE_STORAGE
  CT_PASSWORD OPENCANARY_VERSION ADMIN_PORT ADMIN_PASSWORD

Wichtig:
  Admin-Web-UI (Port ${ADMIN_PORT}): Login Benutzer "admin" + Passwort – wird am
  Ende der Erfolgsmeldung angezeigt und steht in /etc/opencanaryd/admin.env.
  OpenCanary selbst hat KEINE Web-UI. Port 22 im Container ist der Fake-SSH-Dienst,
  kein echter SSH-Server – Verwaltung nur über "pct enter <CTID>" auf dem Host.
  Log ansehen: pct exec <CTID> -- tail -n 50 -f ${OC_LOG_FILE} | jq .

Beispiele:
  bash $0
  CTID=150 CPU=1 RAM=1024 DISK=4 bash $0 --non-interactive
  bash $0 --update --id 150
  bash $0 --status
  bash $0 --uninstall --yes --id 150
EOF
}

# ── Argumente ────────────────────────────────────────────────────────────────
# `bash -c "$(wget …)" --id 150` setzt $0 auf "--id" (und $1 auf "150") –
# `bash -c "$(wget …)" -- --update` setzt $0 auf "--" und $1 auf "--update".
# Copy-Paste kann ein überzähliges Anführungszeichen hinterlassen.
parse_args() {
  local -a args=("$@")
  if [[ "$0" == -* && "$0" != "--" ]]; then
    args=("$0" "${args[@]}")
  fi
  local i=0 arg
  while ((i < ${#args[@]})); do
    arg="${args[$i]}"
    case "$arg" in
      ""|"--"|"\""|"'")  ;;
      --update)          ACTION="update" ;;
      --status)          ACTION="status" ;;
      --uninstall)       ACTION="uninstall" ;;
      --yes|-y)          ASSUME_YES=1 ;;
      --id)
        ((i + 1 < ${#args[@]})) || { msg_err "--id braucht eine Container-ID."; exit 1; }
        i=$((i + 1)); CTID="${args[$i]}" ;;
      --id=*)            CTID="${arg#*=}" ;;
      --debug|-x)        set -x ;;
      --non-interactive) NON_INTERACTIVE=1 ;;
      -h|--help)         usage; exit 0 ;;
      *)                 msg_err "Unbekannte Option: $arg"; usage; exit 1 ;;
    esac
    i=$((i + 1))
  done
}
parse_args "$@"

require_root() {
  [[ ${EUID:-$(id -u)} -eq 0 ]] || {
    msg_err "Bitte als root ausführen (Proxmox-Shell oder sudo -i)."
    exit 1
  }
  command -v pct >/dev/null || {
    msg_err "pct nicht gefunden – läuft das auf einem Proxmox-VE-Host?"
    exit 1
  }
}

# ── Interaktion ──────────────────────────────────────────────────────────────
ask() { # <prompt> <default> <zielvariable>
  local prompt=$1 default=$2 __var=$3 answer=""
  if ((NON_INTERACTIVE)); then
    printf -v "$__var" '%s' "$default"
    return
  fi
  if [[ -n "$default" ]]; then
    read -erp "${prompt} [${default}]: " answer
  else
    read -erp "${prompt}: " answer
  fi
  printf -v "$__var" '%s' "${answer:-$default}"
}

ask_yes_no() { # <prompt> <default: y|n>
  local prompt=$1 default=${2:-n} answer=""
  if ((NON_INTERACTIVE)); then
    [[ "$default" == "y" ]]
    return
  fi
  read -r -p "${prompt} [j/N]: " answer
  answer=${answer:-$default}
  [[ "$answer" =~ ^[jJyY]$ ]]
}

# ── Container-Helfer ─────────────────────────────────────────────────────────
next_free_id() {
  local id
  id=$(pvesh get /cluster/nextid --output-format json 2>/dev/null | tr -d '"' || true)
  [[ "$id" =~ ^[0-9]+$ ]] || id=100
  while pct status "$id" &>/dev/null || qm status "$id" &>/dev/null; do
    id=$((id + 1))
  done
  printf '%s\n' "$id"
}

validate_ctid() {
  local id=$1
  [[ "$id" =~ ^[0-9]+$ ]] || { msg_err "CTID muss numerisch sein (ist: ${id:-leer})."; return 1; }
  ((id >= 100 && id <= 999999999)) || {
    msg_err "CTID muss zwischen 100 und 999999999 liegen."
    return 1
  }
  if pct status "$id" &>/dev/null || qm status "$id" &>/dev/null; then
    msg_err "ID $id ist bereits belegt (CT oder VM)."
    return 1
  fi
  return 0
}

ct_running() {
  local st
  st=$(pct status "$1" 2>/dev/null) || return 1
  [[ "$st" == *running* ]]
}

ct_hostname() {
  pct config "$1" 2>/dev/null | awk -F': *' '/^hostname:/ {print $2; exit}' | tr -d '\r' || true
}

require_ours_ct() {
  local hn
  hn=$(ct_hostname "$CTID")
  if [[ "$hn" != "$APP_SLUG" ]]; then
    msg_err "CT ${CTID} gehört nicht zu ${APP_NAME} (Hostname: ${hn:-unbekannt}, erwartet: ${APP_SLUG})."
    exit 1
  fi
}

find_existing_ct() {
  # pct list zeigt in der letzten Spalte den CT-Hostnamen (Name). Direkt daraus
  # lesen statt für jeden CT einzeln `pct config` aufzurufen – auf Hosts mit
  # vielen CTs spart das ~30-60 s pro --status/--update/--uninstall.
  local id
  id=$(pct list 2>/dev/null | awk -v n="$APP_SLUG" '
    NR > 1 {
      line = $0
      sub(/[[:space:]]+$/, "", line)
      nf = split(line, f, /[[:space:]]+/)
      if (nf >= 3 && f[nf] == n) { print f[1]; exit }
    }') || true
  [[ -n "$id" ]] || return 1
  printf '%s\n' "$id"
}

installed_http_port() {
  local p=""
  p=$(pct exec "$CTID" -- python3 -c 'import json; print(int(json.load(open("/etc/opencanaryd/opencanary.conf")).get("http.port", 80)))' 2>/dev/null | tr -d '\r\n' || true)
  [[ "$p" =~ ^[0-9]+$ ]] || p=80
  printf '%s\n' "$p"
}

# ── Admin-Web-UI: Zugangsdaten + Dateien ─────────────────────────────────────
generate_admin_password() {
  openssl rand -hex 8
}

write_admin_env() {
  printf 'ADMIN_USER=%s\nADMIN_PASSWORD=%s\n' "$ADMIN_USER" "$ADMIN_PASSWORD" \
    | pct exec "$CTID" -- tee "$ADMIN_ENV_FILE" >/dev/null
  pct exec "$CTID" -- chown root:"$SERVICE_USER" "$ADMIN_ENV_FILE"
  pct exec "$CTID" -- chmod 640 "$ADMIN_ENV_FILE"
}

load_admin_credentials() {
  local raw
  raw=$(pct exec "$CTID" -- cat "$ADMIN_ENV_FILE" 2>/dev/null | tr -d '\r' || true)
  ADMIN_USER=$(printf '%s\n' "$raw" | awk -F= '/^ADMIN_USER=/{sub(/^[^=]*=/,""); print; exit}')
  ADMIN_PASSWORD=$(printf '%s\n' "$raw" | awk -F= '/^ADMIN_PASSWORD=/{sub(/^[^=]*=/,""); print; exit}')
  [[ -n "$ADMIN_USER" ]] || ADMIN_USER="admin"
  [[ -n "$ADMIN_PASSWORD" ]]
}

install_admin_file() { # <pfad relativ zu deploy/admin/> <ziel im CT>
  local rel=$1 dest=$2 tmp size
  tmp=$(mktemp)
  if ! curl -fsSL --retry 3 --retry-delay 2 --max-time 30 \
    -o "$tmp" "${REPO_RAW_URL}/deploy/admin/${rel}"; then
    rm -f "$tmp"
    msg_err "Admin-UI-Datei konnte nicht geladen werden: deploy/admin/${rel}"
    exit 1
  fi
  size=$(stat -c%s "$tmp" 2>/dev/null || echo 0)
  if ((size < 50)); then
    rm -f "$tmp"
    msg_err "Admin-UI-Datei ist unerwartet klein (${size} Bytes): deploy/admin/${rel}"
    exit 1
  fi
  pct exec "$CTID" -- tee "$dest" >/dev/null < "$tmp"
  rm -f "$tmp"
  pct exec "$CTID" -- chmod 644 "$dest"
}

install_admin_ui() {
  CURRENT_STAGE="Admin-Web-UI"
  msg_info "Installiere Admin-Web-UI nach ${ADMIN_DIR} (Port ${ADMIN_PORT})"
  pct exec "$CTID" -- install -d -m 755 "$ADMIN_DIR" "$ADMIN_DIR/static" "$ADMIN_DIR/static/icons"
  local rel
  for rel in opencanary_admin.py \
    static/index.html static/style.css static/app.js \
    static/manifest.webmanifest static/sw.js \
    static/icons/favicon.svg static/icons/icon-192.png \
    static/icons/icon-512.png static/icons/icon-512-maskable.png \
    static/icons/apple-touch-icon-180.png; do
    install_admin_file "$rel" "$ADMIN_DIR/$rel"
  done
  msg_ok "Admin-Web-UI-Dateien installiert"
}

# ── Validierung ──────────────────────────────────────────────────────────────
validate_settings() {
  [[ "$CPU" =~ ^[0-9]+$ ]] && ((CPU >= 1 && CPU <= 64)) || {
    msg_err "CPU muss zwischen 1 und 64 liegen (ist: ${CPU})."; exit 1; }
  [[ "$RAM" =~ ^[0-9]+$ ]] && ((RAM >= 512 && RAM <= 1048576)) || {
    msg_err "RAM muss zwischen 512 und 1048576 MB liegen (ist: ${RAM})."; exit 1; }
  [[ "$DISK" =~ ^[0-9]+$ ]] && ((DISK >= 4 && DISK <= 4096)) || {
    msg_err "DISK muss zwischen 4 und 4096 GB liegen (ist: ${DISK})."; exit 1; }
  [[ "$UNPRIV" == "0" || "$UNPRIV" == "1" ]] || {
    msg_err "UNPRIV muss 0 oder 1 sein."; exit 1; }
  [[ -n "$BRIDGE" ]] || { msg_err "BRIDGE darf nicht leer sein."; exit 1; }
  if [[ -n "$STATIC_IP" ]]; then
    [[ "$STATIC_IP" =~ ^[0-9.]+/[0-9]{1,2}$ ]] || {
      msg_err "STATIC_IP muss CIDR sein, z. B. 192.168.1.50/24."; exit 1; }
    [[ -n "$GATEWAY" ]] || {
      msg_err "STATIC_IP gesetzt, aber GATEWAY fehlt."; exit 1; }
  fi
  [[ "$ADMIN_PORT" =~ ^[0-9]+$ ]] && ((ADMIN_PORT >= 1024 && ADMIN_PORT <= 65535)) || {
    msg_err "ADMIN_PORT muss zwischen 1024 und 65535 liegen (ist: ${ADMIN_PORT})."; exit 1; }
  local reserved
  for reserved in 21 22 23 69 80 123 443 1433 3306 3389 5060 5900 6379 8080 9418 27017; do
    if ((ADMIN_PORT == reserved)); then
      msg_err "ADMIN_PORT ${ADMIN_PORT} kollidiert mit Köder-Port ${reserved}."
      exit 1
    fi
  done
  return 0
}

# ── Storage: Thin-Pools zuerst, aber nur mit Reserve ─────────────────────────
select_storage() {
  if [[ -n "$STORAGE" ]]; then
    local known
    known=$(pvesm status --content rootdir 2>/dev/null | awk -v s="$STORAGE" 'NR>1 && $1 == s {print $1; exit}' || true)
    if [[ "$known" != "$STORAGE" ]]; then
      msg_err "Storage '$STORAGE' existiert nicht oder unterstützt kein rootdir."
      exit 1
    fi
    msg_warn "Storage '${STORAGE}' explizit vorgegeben – Platz/Reserve selbst geprüft?"
    return
  fi

  # pvesm status: Name Type Status Total Used Available %. PVE 9 druckt KiB
  # (Header enthält "KiB"), ältere Versionen Bytes – der Header verrät die Einheit.
  local -a rows=()
  mapfile -t rows < <(pvesm status --content rootdir 2>/dev/null | LC_ALL=C awk '
    NR==1 { kib = ($0 ~ /KiB/) ? 1 : 0; next }
    $3 != "active" { next }
    {
      total = $4
      avail = $(NF-1)
      div = kib ? 1048576 : 1073741824
      printf "%s %s %.1f %.1f\n", $1, $2, total / div, avail / div
    }')

  local thin_pick="" thin_pick_avail="" other_pick="" other_pick_avail=""
  local row name type total_gb avail_gb reserve_gb fits
  for row in "${rows[@]}"; do
    read -r name type total_gb avail_gb <<< "$row"
    case "$type" in
      lvmthin|zfspool|btrfs)
        # Thin-Pool nur wählen, wenn nach der Disk mind. 25 % (min. 5 GB) frei bleiben.
        reserve_gb=$(LC_ALL=C awk -v t="$total_gb" 'BEGIN { r = t + 0; r = r * 0.25; if (r < 5) r = 5; printf "%.1f", r }')
        fits=$(LC_ALL=C awk -v a="$avail_gb" -v d="$DISK" -v r="$reserve_gb" \
          'BEGIN { a += 0; d += 0; r += 0; print (a - d >= r) ? "1" : "0" }')
        ((fits)) && [[ -z "$thin_pick" ]] && { thin_pick="$name"; thin_pick_avail="$avail_gb"; }
        ;;
      dir|lvm)
        # Andere Storages brauchen mindestens die Disk-Größe frei.
        fits=$(LC_ALL=C awk -v a="$avail_gb" -v d="$DISK" 'BEGIN { a += 0; d += 0; print (a >= d) ? "1" : "0" }')
        ((fits)) && [[ -z "$other_pick" ]] && { other_pick="$name"; other_pick_avail="$avail_gb"; }
        ;;
    esac
  done

  if [[ -n "$thin_pick" ]]; then
    STORAGE="$thin_pick"
    msg_info "Storage automatisch gewählt: ${STORAGE} (Thin-Pool, ${thin_pick_avail} GB frei)"
  elif [[ -n "$other_pick" ]]; then
    STORAGE="$other_pick"
    msg_info "Storage automatisch gewählt: ${STORAGE} (${other_pick_avail} GB frei)"
    msg_info "Hinweis: Thin-Pool hatte nicht genug Platz/Reserve – daher ${STORAGE}."
  else
    msg_err "Kein Storage hat genug freien Platz für ${DISK} GB (Thin-Pool zusätzlich mit 25 %/min. 5 GB Reserve)."
    msg_info "pvesm status prüfen, aufräumen, kleineres Disk wählen oder STORAGE explizit setzen."
    exit 1
  fi
}

# ── Template ─────────────────────────────────────────────────────────────────
select_template() {
  CURRENT_STAGE="Template"
  local arch tpl
  arch=$(dpkg --print-architecture 2>/dev/null || echo amd64)
  msg_info "Aktualisiere Template-Liste (pveam update)"
  pveam update >/dev/null 2>&1 || true

  tpl=$(pveam available --section system 2>/dev/null \
    | awk -v p="^${DEFAULT_OS}-${DEFAULT_OS_VERSION}-standard_" -v a="_${arch}." \
        '$2 ~ p && index($2, a) > 0 {print $2}' \
    | sort -V | tail -n1)
  [[ -n "$tpl" ]] || {
    msg_err "Kein Template ${DEFAULT_OS}-${DEFAULT_OS_VERSION}-standard für Architektur ${arch} verfügbar."
    exit 1
  }

  local tpl_vols=""
  tpl_vols=$(pveam list "$TEMPLATE_STORAGE" 2>/dev/null || true)
  if [[ "$tpl_vols" != *"/${tpl}"* ]]; then
    msg_info "Lade Template ${tpl} nach ${TEMPLATE_STORAGE}"
    pveam download "$TEMPLATE_STORAGE" "$tpl" >/dev/null 2>&1 || true
    tpl_vols=$(pveam list "$TEMPLATE_STORAGE" 2>/dev/null || true)
  fi

  TEMPLATE_VOLID=$(printf '%s\n' "$tpl_vols" | awk -v b="$tpl" '
    {
      line = $0
      sub(/^.*\//, "", line)
      sub(/[[:space:]].*$/, "", line)
      if (line == b) { print $1; exit }
    }' || true)
  [[ -n "$TEMPLATE_VOLID" ]] || {
    msg_err "Template ${tpl} wurde nicht in '${TEMPLATE_STORAGE}' gefunden (pveam list ${TEMPLATE_STORAGE})."
    exit 1
  }
  msg_ok "Template: ${TEMPLATE_VOLID}"
}

# ── Version von der offiziellen Quelle (PyPI) ────────────────────────────────
resolve_version() {
  local v=""
  if [[ -n "$OPENCANARY_VERSION" ]]; then
    v="$OPENCANARY_VERSION"
  else
    v=$(curl -fsSL --max-time 20 "https://pypi.org/pypi/opencanary/json" 2>/dev/null \
      | python3 -c 'import json,sys; print(json.load(sys.stdin).get("info",{}).get("version",""))' 2>/dev/null \
      || true)
    if [[ -z "$v" ]]; then
      msg_warn "PyPI-Version nicht ermittelbar – nutze Fallback ${DEFAULT_OPENCANARY_VERSION}." >&2
      v="$DEFAULT_OPENCANARY_VERSION"
    fi
  fi
  [[ "$v" =~ ^[0-9][0-9A-Za-z.+_-]*$ ]] || {
    msg_err "Ungültige OpenCanary-Version: ${v}"; exit 1; }
  printf '%s\n' "$v"
}

# ── Container ────────────────────────────────────────────────────────────────
create_container() {
  CURRENT_STAGE="Container-Erstellung"
  local net="name=eth0,bridge=${BRIDGE}"
  if [[ -n "$STATIC_IP" ]]; then
    net+=",ip=${STATIC_IP}"
    [[ -n "$GATEWAY" ]] && net+=",gw=${GATEWAY}"
  else
    net+=",ip=dhcp"
  fi

  local -a args=(
    "$CTID" "$TEMPLATE_VOLID"
    --hostname "$APP_SLUG"
    --cores "$CPU"
    --memory "$RAM"
    --swap "$RAM"
    --rootfs "${STORAGE}:${DISK}"
    --net0 "$net"
    --unprivileged "$UNPRIV"
    --features "nesting=1,keyctl=1"
    --onboot 1
    --start 1
    --description "${APP_NAME} - ${REPO_URL}"
  )
  [[ -n "$CT_PASSWORD" ]] && args+=(--password "$CT_PASSWORD")

  msg_info "Erstelle Container ${CTID}: ${CPU} vCPU, ${RAM} MB RAM, ${DISK} GB Disk, ${STORAGE}"
  pct create "${args[@]}"
  # onboot nach dem Anlegen explizit setzen und verifizieren (Autostart nach Host-Reboot).
  pct set "$CTID" --onboot 1 >/dev/null
  local ob
  ob=$(pct config "$CTID" 2>/dev/null | awk -F': *' '/^onboot:/ {print $2; exit}' || true)
  [[ "$ob" == "1" ]] || {
    msg_err "onboot konnte nicht auf 1 gesetzt werden (ist: ${ob:-leer})."
    exit 1
  }
  msg_ok "Container ${CTID} erstellt und gestartet (onboot: 1)"
}

wait_for_container() {
  CURRENT_STAGE="Container-Start"
  local i
  for ((i = 1; i <= 60; i++)); do
    ct_running "$CTID" && break
    sleep 1
  done
  ct_running "$CTID" || {
    msg_err "Container ${CTID} läuft nach 60 s nicht."
    exit 1
  }

  for ((i = 1; i <= 90; i++)); do
    CT_IP=$(pct exec "$CTID" -- ip -4 -o addr show dev eth0 2>/dev/null \
      | awk '{print $4}' | cut -d/ -f1 | head -n1 | tr -d '\r' || true)
    [[ -n "$CT_IP" ]] && break
    sleep 1
  done
  [[ -n "$CT_IP" ]] || {
    msg_err "Container ${CTID} hat keine IPv4-Adresse erhalten."
    pct exec "$CTID" -- ip addr || true
    exit 1
  }
  msg_ok "Container-IP: ${CT_IP}"
}

# ── Laufzeit im Container ────────────────────────────────────────────────────
install_runtime() {
  CURRENT_STAGE="Laufzeit (APT)"
  msg_info "Installiere Python 3 + Build-Abhängigkeiten im Container"
  pct exec "$CTID" -- env DEBIAN_FRONTEND=noninteractive bash -s <<'INNER'
set -Eeuo pipefail
export DEBIAN_FRONTEND=noninteractive
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

# apt-Lock-Retry: bei parallelen apt-Läufen im frischen CT bis zu 5× warten.
ok=0
for attempt in 1 2 3 4 5; do
  if apt-get update -qq -o Acquire::Retries=3 \
    && apt-get install -y -qq --no-install-recommends -o Acquire::Retries=3 \
         ca-certificates curl openssl python3 python3-venv python3-dev build-essential \
         libssl-dev libffi-dev jq iproute2 tzdata procps; then
    ok=1
    break
  fi
  echo "apt-Versuch ${attempt} fehlgeschlagen (evtl. Lock) – warte 10 s" >&2
  sleep 10
done
[[ "$ok" -eq 1 ]] || { echo "apt-Installation nach 5 Versuchen fehlgeschlagen." >&2; exit 1; }
apt-get check >/dev/null
for pkg in ca-certificates curl openssl python3 python3-venv jq iproute2 tzdata; do
  dpkg -s "$pkg" >/dev/null 2>&1 || { echo "Paket ${pkg} fehlt nach apt-Installation." >&2; exit 1; }
done
timedatectl set-timezone Europe/Berlin >/dev/null 2>&1 || true

# Das Proxmox-Debian-Template bringt echte Dienste mit, die Köder-Ports belegen:
# ssh.socket/ssh.service (sshd) hört auf Port 22 – genau dem Fake-SSH-Köder.
# Deshalb echten SSH-Dienst stoppen, deaktivieren und maskieren (Verwaltung
# läuft ausschließlich über "pct enter" auf dem Proxmox-Host).
for unit in ssh.socket ssh.service sshd-keygen.service; do
  systemctl disable --now "$unit" >/dev/null 2>&1 || true
  systemctl mask "$unit" >/dev/null 2>&1 || true
done
# Postfix (nur 127.0.0.1:25) wird für den Honeypot nicht gebraucht.
systemctl disable --now postfix.service >/dev/null 2>&1 || true

python3 --version
INNER
  msg_ok "Laufzeit bereit"
}

# Installiert/aktualisiert OpenCanary im venv und legt Benutzer, Verzeichnisse + TLS-Zertifikat an.
run_app_install_inner() {
  local version=$1
  msg_info "Installiere OpenCanary ${version} im Container (venv + pip) ..."
  pct exec "$CTID" -- env DEBIAN_FRONTEND=noninteractive bash -s -- "$version" "$SERVICE_USER" "$INSTALL_DIR" <<'INNER'
set -Eeuo pipefail
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
VERSION="$1"
SERVICE_USER="$2"
INSTALL_DIR="$3"

if ! id -u "$SERVICE_USER" >/dev/null 2>&1; then
  useradd --system --home-dir /var/lib/opencanary --no-create-home --shell /usr/sbin/nologin "$SERVICE_USER"
fi

install -d -m 755 "$INSTALL_DIR"
install -d -m 750 -o "$SERVICE_USER" -g "$SERVICE_USER" \
  /var/lib/opencanary /var/lib/opencanary/ssh /var/log/opencanary
install -d -m 755 /etc/opencanaryd
install -d -m 750 -o root -g "$SERVICE_USER" /etc/ssl/opencanary

touch /var/log/opencanary/opencanary.log
chown "$SERVICE_USER:$SERVICE_USER" /var/log/opencanary/opencanary.log
chmod 640 /var/log/opencanary/opencanary.log

if [ ! -x "$INSTALL_DIR/venv/bin/python" ]; then
  python3 -m venv "$INSTALL_DIR/venv"
fi
"$INSTALL_DIR/venv/bin/python" -m pip install --quiet --upgrade pip
"$INSTALL_DIR/venv/bin/python" -m pip install --quiet --no-cache-dir --upgrade "opencanary==${VERSION}"
installed=$("$INSTALL_DIR/venv/bin/python" -c 'import opencanary; print(opencanary.__version__)')
if [ "$installed" != "$VERSION" ]; then
  echo "Versionskonflikt: installiert ${installed}, erwartet ${VERSION}" >&2
  exit 1
fi
printf '%s\n' "$installed" > "$INSTALL_DIR/VERSION"
chmod 644 "$INSTALL_DIR/VERSION"

if [ ! -s /etc/ssl/opencanary/opencanary.pem ] || [ ! -s /etc/ssl/opencanary/opencanary.key ]; then
  openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj "/CN=opencanary" \
    -keyout /etc/ssl/opencanary/opencanary.key \
    -out /etc/ssl/opencanary/opencanary.pem >/dev/null 2>&1
fi
chown root:"$SERVICE_USER" /etc/ssl/opencanary/opencanary.key /etc/ssl/opencanary/opencanary.pem
chmod 640 /etc/ssl/opencanary/opencanary.key /etc/ssl/opencanary/opencanary.pem
echo "OpenCanary ${installed} in ${INSTALL_DIR}/venv installiert"
INNER
  msg_ok "OpenCanary ${version} im venv bereit"
}

install_config_file() {
  CURRENT_STAGE="Konfiguration"
  local conf_tmp check_out
  if pct exec "$CTID" -- test -f "$CONFIG_FILE"; then
    msg_info "Bestehende Konfiguration bleibt erhalten (${CONFIG_FILE})"
  else
    conf_tmp=$(mktemp)
    if ! curl -fsSL --retry 3 --retry-delay 2 --max-time 30 \
      -o "$conf_tmp" "${REPO_RAW_URL}/deploy/opencanary.conf"; then
      rm -f "$conf_tmp"
      msg_err "OpenCanary-Konfiguration konnte nicht geladen werden (${REPO_RAW_URL}/deploy/opencanary.conf)."
      exit 1
    fi
    if ! python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert "logger" in d and "http.port" in d' "$conf_tmp" 2>/dev/null; then
      rm -f "$conf_tmp"
      msg_err "Geladene opencanary.conf ist kein gültiges JSON."
      exit 1
    fi
    pct exec "$CTID" -- tee "$CONFIG_FILE" >/dev/null < "$conf_tmp"
    rm -f "$conf_tmp"
    pct exec "$CTID" -- chown root:"$SERVICE_USER" "$CONFIG_FILE"
    pct exec "$CTID" -- chmod 640 "$CONFIG_FILE"
    msg_ok "Konfiguration nach ${CONFIG_FILE} geschrieben"
  fi

  # Werteprüfung mit der installierten OpenCanary-Version (Doppelbelegungen, Ports, Typen).
  if ! check_out=$(pct exec "$CTID" -- "$VENV_DIR/bin/python" -c 'from opencanary.config import Config; c = Config(); errs = c.checkValues(); [print(e) for e in errs]; raise SystemExit(1 if errs else 0)' 2>&1); then
    printf '%s\n' "$check_out" >&2
    msg_err "OpenCanary-Konfiguration ist ungültig (${CONFIG_FILE})."
    exit 1
  fi
  msg_ok "Konfiguration validiert (OpenCanary Config.checkValues)"
}

setup_service() {
  CURRENT_STAGE="systemd-Service"
  local unit_tmp admin_unit_tmp
  unit_tmp=$(mktemp)
  admin_unit_tmp=$(mktemp)
  msg_info "Lade systemd-Unit ${REPO_RAW_URL}/deploy/opencanary.service"
  if ! curl -fsSL --retry 3 --retry-delay 2 --max-time 30 \
    -o "$unit_tmp" "${REPO_RAW_URL}/deploy/opencanary.service"; then
    rm -f "$unit_tmp" "$admin_unit_tmp"
    msg_err "systemd-Unit konnte nicht geladen werden."
    exit 1
  fi
  if ! grep -F 'ExecStart=/opt/opencanary/venv/bin/opencanaryd' "$unit_tmp" >/dev/null; then
    rm -f "$unit_tmp" "$admin_unit_tmp"
    msg_err "systemd-Unit ungültig (ExecStart fehlt)."
    exit 1
  fi
  pct exec "$CTID" -- tee "$UNIT_FILE" >/dev/null < "$unit_tmp"
  rm -f "$unit_tmp"

  msg_info "Lade systemd-Unit ${REPO_RAW_URL}/deploy/opencanary-admin.service"
  if ! curl -fsSL --retry 3 --retry-delay 2 --max-time 30 \
    -o "$admin_unit_tmp" "${REPO_RAW_URL}/deploy/opencanary-admin.service"; then
    rm -f "$admin_unit_tmp"
    msg_err "systemd-Unit für die Admin-Web-UI konnte nicht geladen werden."
    exit 1
  fi
  if ! grep -F 'ExecStart=/usr/bin/python3 /opt/opencanary/admin/opencanary_admin.py' "$admin_unit_tmp" >/dev/null; then
    rm -f "$admin_unit_tmp"
    msg_err "systemd-Unit der Admin-Web-UI ungültig (ExecStart fehlt)."
    exit 1
  fi
  sed -e "s/__ADMIN_PORT__/${ADMIN_PORT}/g" "$admin_unit_tmp" \
    | pct exec "$CTID" -- tee "/etc/systemd/system/${ADMIN_SERVICE}.service" >/dev/null
  rm -f "$admin_unit_tmp"

  pct exec "$CTID" -- chmod 644 "$UNIT_FILE" "/etc/systemd/system/${ADMIN_SERVICE}.service"
  pct exec "$CTID" -- systemctl daemon-reload
  pct exec "$CTID" -- systemctl enable "$SERVICE_NAME" >/dev/null
  pct exec "$CTID" -- systemctl enable "$ADMIN_SERVICE" >/dev/null
  msg_ok "Services ${SERVICE_NAME}.service und ${ADMIN_SERVICE}.service aktiviert (Autostart)"
}

# ── Verifikation ─────────────────────────────────────────────────────────────
ss_has_port() { # <ss-output> <port>
  local out=$1 port=$2
  printf '%s\n' "$out" | LC_ALL=C awk -v p=":$port" '
    {
      addr = $4
      if (length(addr) >= length(p) && substr(addr, length(addr) - length(p) + 1) == p) { found = 1 }
    }
    END { exit(found ? 0 : 1) }'
}

show_diagnostics() {
  msg_info "---- Diagnose ----"
  pct exec "$CTID" -- systemctl status "$SERVICE_NAME" --no-pager -l 2>&1 | tail -n 20 || true
  pct exec "$CTID" -- journalctl -u "$SERVICE_NAME" -n 100 --no-pager 2>&1 || true
  pct exec "$CTID" -- systemctl status "$ADMIN_SERVICE" --no-pager -l 2>&1 | tail -n 15 || true
  pct exec "$CTID" -- journalctl -u "$ADMIN_SERVICE" -n 60 --no-pager 2>&1 || true
  pct exec "$CTID" -- ss -ltnup 2>&1 || true
  pct exec "$CTID" -- tail -n 40 "$OC_LOG_FILE" 2>&1 || true
}

verify_admin_ui() {
  local i active=0 ok=1 health_ok=0 code body resp
  for ((i = 1; i <= 30; i++)); do
    if pct exec "$CTID" -- systemctl is-active --quiet "$ADMIN_SERVICE" 2>/dev/null; then
      active=1
      break
    fi
    sleep 2
  done
  if ((active)); then
    msg_ok "Admin-UI-Service ${ADMIN_SERVICE} ist aktiv"
  else
    msg_err "Admin-UI-Service ${ADMIN_SERVICE} ist NICHT aktiv"
    ok=0
  fi

  for ((i = 1; i <= 45; i++)); do
    resp=$(curl -sS --max-time 5 -w $'\n%{http_code}' "http://${CT_IP}:${ADMIN_PORT}/health" 2>/dev/null || true)
    code="${resp##*$'\n'}"
    body="${resp%$'\n'*}"
    if [[ "$code" == "200" && "$body" == *'"ok"'* ]]; then
      health_ok=1
      break
    fi
    sleep 2
  done
  if ((health_ok)); then
    msg_ok "Admin-UI: GET http://${CT_IP}:${ADMIN_PORT}/health -> 200"
  else
    msg_err "Admin-UI antwortet nicht auf Port ${ADMIN_PORT} (HTTP ${code:-000})"
    ok=0
  fi

  resp=$(curl -sS --max-time 8 -w $'\n%{http_code}' "http://${CT_IP}:${ADMIN_PORT}/" 2>/dev/null || true)
  code="${resp##*$'\n'}"
  body="${resp%$'\n'*}"
  if [[ "$code" == "200" && "$body" == *"OpenCanary"* ]]; then
    msg_ok "Admin-UI Login-Seite erreichbar"
  else
    msg_err "Admin-UI Login-Seite nicht erreichbar (HTTP ${code:-000})"
    ok=0
  fi

  code=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 8 "http://${CT_IP}:${ADMIN_PORT}/api/status" 2>/dev/null || true)
  if [[ "$code" == "401" ]]; then
    msg_ok "Admin-UI API ohne Login blockiert (HTTP 401)"
  else
    msg_err "Admin-UI API nicht geschützt (HTTP ${code:-000}, erwartet 401)"
    ok=0
  fi

  resp=$(curl -sS --max-time 8 -u "${ADMIN_USER}:${ADMIN_PASSWORD}" -w $'\n%{http_code}' \
    "http://${CT_IP}:${ADMIN_PORT}/api/status" 2>/dev/null || true)
  code="${resp##*$'\n'}"
  body="${resp%$'\n'*}"
  if [[ "$code" == "200" ]] && printf '%s' "$body" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d.get("ok") is True and d.get("service") == "active"' 2>/dev/null; then
    msg_ok "Admin-UI Login (${ADMIN_USER}) OK, Dienststatus active"
  else
    msg_err "Admin-UI Login/Status-API fehlgeschlagen (HTTP ${code:-000})"
    ok=0
  fi

  if ((!ok)); then
    return 1
  fi
  return 0
}

verify() {
  CURRENT_STAGE="Verifikation"
  local ok=1 i active=0 http_ok=0 http_port code body resp
  local tcp_out udp_out missing="" p
  local log_ok=0 ps_out proc_ok=0

  for ((i = 1; i <= 30; i++)); do
    if pct exec "$CTID" -- systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null; then
      active=1
      break
    fi
    sleep 2
  done
  if ((active)); then
    msg_ok "Service ${SERVICE_NAME} ist aktiv"
  else
    msg_err "Service ${SERVICE_NAME} ist NICHT aktiv"
    ok=0
  fi

  http_port=$(installed_http_port)
  for ((i = 1; i <= 60; i++)); do
    resp=$(curl -sSL --max-time 8 -w $'\n%{http_code}' "http://${CT_IP}:${http_port}/" 2>/dev/null || true)
    code="${resp##*$'\n'}"
    body="${resp%$'\n'*}"
    if [[ "$code" == "200" && "$body" == *"$HEALTH_BODY_MARKER"* ]]; then
      http_ok=1
      break
    fi
    sleep 2
  done
  if ((http_ok)); then
    msg_ok "HTTP-Köder: GET http://${CT_IP}:${http_port}/ -> 200 (Fake-NAS-Login, Skin nasLogin)"
  else
    msg_err "HTTP-Köder antwortet nicht wie erwartet (Port ${http_port}, HTTP ${code:-000})"
    ok=0
  fi

  tcp_out=$(pct exec "$CTID" -- ss -ltnH 2>/dev/null || true)
  udp_out=$(pct exec "$CTID" -- ss -lunH 2>/dev/null || true)
  for p in "${EXPECTED_TCP_PORTS[@]}"; do
    if ! ss_has_port "$tcp_out" "$p"; then missing+=" tcp/$p"; fi
  done
  for p in "${EXPECTED_UDP_PORTS[@]}"; do
    if ! ss_has_port "$udp_out" "$p"; then missing+=" udp/$p"; fi
  done
  if [[ -z "$missing" ]]; then
    msg_ok "Alle ${#EXPECTED_TCP_PORTS[@]} TCP- und ${#EXPECTED_UDP_PORTS[@]} UDP-Köder-Ports lauschen"
  else
    msg_err "Köder-Ports lauschen nicht:${missing}"
    ok=0
  fi

  # Der HTTP-Test muss als JSON-Event (logtype 3000 = HTTP GET) im Log angekommen sein.
  for ((i = 1; i <= 15; i++)); do
    if pct exec "$CTID" -- jq -s -e 'any(.[]; .logtype == 3000)' "$OC_LOG_FILE" >/dev/null 2>&1; then
      log_ok=1
      break
    fi
    sleep 1
  done
  if ((log_ok)); then
    msg_ok "Logging: HTTP-Ereignis (logtype 3000) in ${OC_LOG_FILE}"
  else
    msg_err "Kein HTTP-Ereignis im Log gefunden (${OC_LOG_FILE})"
    ok=0
  fi

  # Nach dem Binden der Ports muss twistd auf den Dienstuser gedroppt sein.
  ps_out=$(pct exec "$CTID" -- ps -eo user:32=,args= 2>/dev/null || true)
  if printf '%s\n' "$ps_out" | LC_ALL=C awk '$1 == "opencanary" && $0 ~ /opencanary/ { found = 1 } END { exit(found ? 0 : 1) }'; then
    proc_ok=1
  fi
  if ((proc_ok)); then
    msg_ok "Prozess läuft als Dienstuser opencanary (Privilegien nach Portbindung gedroppt)"
  else
    msg_err "Kein opencanary-Prozess gefunden (läuft der Dienst noch als root?)"
    ok=0
  fi

  if ! verify_admin_ui; then
    ok=0
  fi

  if ((!ok)); then
    show_diagnostics
    msg_err "Installation unvollständig – siehe Ausgabe oben."
    exit 1
  fi
}

summary() {
  local verdict ver http_port storage_info rootfs disk_info
  if [[ "$ACTION" == "update" ]]; then verdict="aktualisiert"; else verdict="installiert"; fi
  ver=$(pct exec "$CTID" -- cat "$INSTALL_DIR/VERSION" 2>/dev/null | tr -d '\r\n' || true)
  [[ -n "$ver" ]] || ver="${OPENCANARY_VERSION:-unbekannt}"
  http_port=$(installed_http_port)
  if [[ -z "$ADMIN_PASSWORD" ]]; then
    load_admin_credentials || true
  fi

  printf '\n'
  msg_ok "${APP_NAME} wurde erfolgreich ${verdict} (Version ${ver})."
  printf '  HTTP-Köder : %shttp://%s:%s/%s  (Fake-Synology-NAS-Login)\n' "$GN" "$CT_IP" "$http_port" "$CL"
  printf '  Köder-Ports: 21, 22*, 23, 69/udp, 80, 123/udp, 443, 1433, 3306, 3389, 5060/udp, 5900, 6379, 8080, 9418, 27017\n'
  printf '               * Port 22 ist der Fake-SSH-Dienst – kein echter SSH-Server!\n'
  printf '  Logdatei   : %s (JSON-Zeilen, Rotation 5 x 10 MB)\n' "$OC_LOG_FILE"
  printf '  Log ansehen: pct exec %s -- tail -n 50 -f %s | jq .\n' "$CTID" "$OC_LOG_FILE"
  printf '  Konfig     : %s\n' "$CONFIG_FILE"
  printf '  Hostname   : %s\n' "$APP_SLUG"
  printf '  CTID       : %s\n' "$CTID"
  rootfs=$(pct config "$CTID" 2>/dev/null | awk -F': ' '/^rootfs/ {print $2; exit}' || true)
  storage_info="${STORAGE:-}"
  if [[ -z "$storage_info" && -n "$rootfs" ]]; then
    storage_info="${rootfs%%:*}"
  fi
  disk_info=$(printf '%s\n' "$rootfs" | sed -n 's/.*size=\([^,]*\).*/\1/p')
  [[ -n "$disk_info" ]] || disk_info="${DISK}G"
  printf '  Ressourcen : %s vCPU, %s MB RAM, %s Disk' "$CPU" "$RAM" "$disk_info"
  [[ -n "$storage_info" ]] && printf ' (%s)' "$storage_info"
  printf '\n'
  if [[ -n "${CT_PASSWORD:-}" ]]; then
    printf '  Root-PW    : %s (nur für Konsolen-Login; wird im Klartext angezeigt – danach ändern!)\n' "$CT_PASSWORD"
  fi
  printf '  Konsole    : pct enter %s  (Verwaltung nur über den Proxmox-Host)\n' "$CTID"
  printf '  Update     : bash -c "$(wget --no-cache --no-cookies -qLO - %s)" -- --update\n' "$RAW_URL"
  printf '  Status     : bash -c "$(wget --no-cache --no-cookies -qLO - %s)" -- --status\n' "$RAW_URL"
  printf '  Entfernen  : bash -c "$(wget --no-cache --no-cookies -qLO - %s)" -- --uninstall --yes\n' "$RAW_URL"
  printf '\n  ══════════════════════════════════════════════════════════\n'
  printf '  Admin-Zugang (direkt anmelden):\n'
  printf '  Admin-Web-UI: %shttp://%s:%s/%s\n' "$GN" "$CT_IP" "$ADMIN_PORT" "$CL"
  if [[ -n "$ADMIN_PASSWORD" ]]; then
    printf '  Admin-Login : Benutzer %s / Passwort %s\n' "$ADMIN_USER" "$ADMIN_PASSWORD"
  else
    printf '  Admin-Login : siehe %s\n' "$ADMIN_ENV_FILE"
  fi
  printf '  ══════════════════════════════════════════════════════════\n'
}

# ── Update ───────────────────────────────────────────────────────────────────
update_script() {
  CURRENT_STAGE="Update"
  pct status "$CTID" &>/dev/null || {
    msg_err "Container ${CTID} existiert nicht."
    exit 1
  }
  require_ours_ct
  if ! ct_running "$CTID"; then
    msg_info "Starte gestoppten Container ${CTID}"
    pct start "$CTID"
  fi
  wait_for_container
  pct exec "$CTID" -- test -f "$VENV_DIR/bin/opencanaryd" || {
    msg_err "CT ${CTID} enthält keine ${APP_NAME}-Installation (${VENV_DIR}/bin/opencanaryd fehlt)."
    exit 1
  }

  local new_ver old_ver conf_hash_before conf_hash_after
  new_ver=$(resolve_version)
  old_ver=$(pct exec "$CTID" -- cat "$INSTALL_DIR/VERSION" 2>/dev/null | tr -d '\r\n' || true)
  [[ -n "$old_ver" ]] || old_ver="unbekannt"
  conf_hash_before=$(pct exec "$CTID" -- sha256sum "$CONFIG_FILE" 2>/dev/null | awk '{print $1}' | tr -d '\r' || true)
  msg_info "Aktualisiere ${APP_NAME}: ${old_ver} -> ${new_ver}"

  # Admin-Zugangsdaten: bestehende behalten, nur anlegen wenn Datei fehlt.
  if pct exec "$CTID" -- test -f "$ADMIN_ENV_FILE"; then
    if load_admin_credentials; then
      msg_info "Bestehende Admin-Web-UI-Zugangsdaten bleiben erhalten (Benutzer: ${ADMIN_USER})"
    else
      ADMIN_USER="admin"
      ADMIN_PASSWORD=$(generate_admin_password)
      write_admin_env
      msg_warn "Admin-Zugangsdaten-Datei war unvollständig – neue Zugangsdaten generiert."
    fi
  else
    ADMIN_USER="admin"
    [[ -n "$ADMIN_PASSWORD" ]] || ADMIN_PASSWORD=$(generate_admin_password)
    write_admin_env
    msg_ok "Admin-Web-UI-Zugangsdaten neu angelegt"
  fi

  run_app_install_inner "$new_ver"
  install_config_file
  install_admin_ui
  setup_service
  pct exec "$CTID" -- systemctl restart "$SERVICE_NAME" "$ADMIN_SERVICE"
  verify

  conf_hash_after=$(pct exec "$CTID" -- sha256sum "$CONFIG_FILE" 2>/dev/null | awk '{print $1}' | tr -d '\r' || true)
  if [[ -n "$conf_hash_before" && "$conf_hash_before" == "$conf_hash_after" ]]; then
    msg_ok "Konfiguration erhalten (SHA-256 ${conf_hash_before:0:12}… unverändert)"
  elif [[ -z "$conf_hash_before" ]]; then
    msg_warn "Konfigurations-Hash vor dem Update nicht ermittelbar – Erhalt nicht prüfbar."
  else
    msg_warn "Konfigurations-Hash hat sich geändert (${conf_hash_before:0:12}… -> ${conf_hash_after:0:12}…)."
  fi
  msg_ok "Update abgeschlossen."
}

# ── Status ───────────────────────────────────────────────────────────────────
status_script() {
  CURRENT_STAGE="Status"
  if [[ -z "$CTID" ]]; then
    CTID=$(find_existing_ct || true)
    [[ -n "$CTID" ]] || {
      msg_err "Keine ${APP_NAME}-Installation gefunden (kein CT mit Hostname ${APP_SLUG})."
      exit 1
    }
  fi
  pct status "$CTID" &>/dev/null || {
    msg_err "CT ${CTID} existiert nicht."
    exit 1
  }
  require_ours_ct

  local state act ver port resp code body events last_raw admin_act admin_code
  state=$(pct status "$CTID" 2>/dev/null | awk '{print $2}')
  printf 'CTID         : %s\n' "$CTID"
  printf 'Status       : %s\n' "${state:-unbekannt}"
  pct config "$CTID" 2>/dev/null | grep -E '^(hostname|onboot|unprivileged|rootfs|net0|features):' || true
  if [[ "$state" != "running" ]]; then
    printf 'Service      : CT gestoppt\n'
    return 0
  fi
  act=$(pct exec "$CTID" -- systemctl is-active "$SERVICE_NAME" 2>/dev/null | tr -d '\r' || true)
  printf 'Service      : %s\n' "${act:-unbekannt}"
  ver=$(pct exec "$CTID" -- cat "$INSTALL_DIR/VERSION" 2>/dev/null | tr -d '\r\n' || true)
  printf 'Version      : %s\n' "${ver:-unbekannt}"
  CT_IP=$(pct exec "$CTID" -- ip -4 -o addr show dev eth0 2>/dev/null \
    | awk '{print $4}' | cut -d/ -f1 | head -n1 | tr -d '\r' || true)
  port=$(installed_http_port)
  printf 'HTTP-Köder   : http://%s:%s/\n' "${CT_IP:-unbekannt}" "$port"
  resp=$(curl -sSL --max-time 8 -w $'\n%{http_code}' "http://${CT_IP}:${port}/" 2>/dev/null || true)
  code="${resp##*$'\n'}"
  body="${resp%$'\n'*}"
  if [[ "$code" == "200" && "$body" == *"$HEALTH_BODY_MARKER"* ]]; then
    printf 'HTTP-Status  : 200 (Fake-NAS-Login)\n'
  else
    printf 'HTTP-Status  : %s (unerwartet)\n' "${code:-000}"
  fi
  admin_act=$(pct exec "$CTID" -- systemctl is-active "$ADMIN_SERVICE" 2>/dev/null | tr -d '\r' || true)
  printf 'Admin-UI     : http://%s:%s/ (Service: %s)\n' "${CT_IP:-unbekannt}" "$ADMIN_PORT" "${admin_act:-unbekannt}"
  admin_code=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 6 "http://${CT_IP}:${ADMIN_PORT}/health" 2>/dev/null || true)
  printf 'Admin-Status : %s\n' "${admin_code:-000}"
  if [[ -z "$ADMIN_PASSWORD" ]]; then
    load_admin_credentials || true
  fi
  if [[ -n "$ADMIN_PASSWORD" ]]; then
    printf 'Admin-Login  : Benutzer %s / Passwort %s\n' "$ADMIN_USER" "$ADMIN_PASSWORD"
  fi
  events=$(pct exec "$CTID" -- bash -c "wc -l < '$OC_LOG_FILE' 2>/dev/null" 2>/dev/null | tr -d ' \r' || true)
  printf 'Log-Events   : %s (Datei: %s)\n' "${events:-unbekannt}" "$OC_LOG_FILE"
  last_raw=$(pct exec "$CTID" -- tail -n 1 "$OC_LOG_FILE" 2>/dev/null | tr -d '\r' || true)
  if [[ -n "$last_raw" ]]; then
    printf 'Letztes Event: %s\n' "$(printf '%s\n' "$last_raw" | python3 -c 'import sys,json
try:
    d = json.load(sys.stdin)
    print("%s  logtype=%s  src=%s -> :%s" % (d.get("local_time_adjusted", "?"), d.get("logtype", "?"), d.get("src_host") or "-", d.get("dst_port", "?")))
except Exception:
    print("unparsebar")' 2>/dev/null || true)"
  fi
  [[ "$act" == "active" ]] || exit 1
}

# ── Deinstallation ───────────────────────────────────────────────────────────
uninstall_script() {
  CURRENT_STAGE="Deinstallation"
  if [[ -z "$CTID" ]]; then
    CTID=$(find_existing_ct || true)
    [[ -n "$CTID" ]] || {
      msg_err "Keine ${APP_NAME}-Installation gefunden (kein CT mit Hostname ${APP_SLUG})."
      exit 0
    }
  fi
  pct status "$CTID" &>/dev/null || {
    msg_info "CT ${CTID} existiert nicht – nichts zu tun."
    exit 0
  }
  require_ours_ct
  if ((ASSUME_YES != 1)); then
    if ((NON_INTERACTIVE)); then
      msg_err "--uninstall im --non-interactive-Modus braucht --yes."
      exit 1
    fi
    if ! ask_yes_no "CT ${CTID} (${APP_SLUG}) inklusive aller Daten endgültig löschen?" n; then
      msg_info "Abgebrochen – nichts gelöscht."
      exit 0
    fi
  fi
  msg_info "Stoppe und lösche CT ${CTID} ..."
  pct stop "$CTID" >/dev/null 2>&1 || true
  pct destroy "$CTID" --purge
  msg_ok "CT ${CTID} (${APP_NAME}) wurde gelöscht."
  pvesm status --content rootdir || true
}

# ── Hauptablauf ──────────────────────────────────────────────────────────────
main() {
  require_root
  : > "$LOG_FILE"
  chmod 600 "$LOG_FILE"
  exec > >(tee -a "$LOG_FILE") 2> >(tee -a "$LOG_FILE" >&2)
  msg_info "Protokoll: ${LOG_FILE}"

  if [[ "$ACTION" == "status" ]]; then
    status_script
    exit 0
  fi
  if [[ "$ACTION" == "uninstall" ]]; then
    uninstall_script
    exit 0
  fi

  if [[ "$ACTION" == "update" ]]; then
    if [[ -z "$CTID" ]]; then
      CTID=$(find_existing_ct || true)
    fi
    if [[ -z "$CTID" ]]; then
      if ((NON_INTERACTIVE)); then
        msg_err "Kein bestehender ${APP_NAME}-CT gefunden – bitte CTID (oder --id) setzen."
        exit 1
      fi
      ask "Container-ID der bestehenden Installation" "" CTID
    fi
    update_script
    summary
    exit 0
  fi

  # Installationspfad: bestehende Installation per Hostname finden (idempotent).
  if [[ -z "$CTID" ]]; then
    local existing
    existing=$(find_existing_ct || true)
    if [[ -n "$existing" ]]; then
      CTID="$existing"
      msg_warn "Bestehende ${APP_NAME}-Installation gefunden: CT ${CTID} (Hostname ${APP_SLUG})."
    else
      CTID=$(next_free_id)
    fi
  fi

  # Idempotenz: existierender Container → Update anbieten statt neu anlegen.
  if pct status "$CTID" &>/dev/null; then
    msg_warn "Container ${CTID} existiert bereits."
    require_ours_ct
    if ask_yes_no "Update von ${APP_NAME} in ${CTID} durchführen?" y; then
      ACTION="update"
      update_script
      summary
      exit 0
    fi
    msg_info "Kein Update gewünscht – beende."
    exit 0
  fi

  validate_settings

  # Interaktive Abfragen (Defaults in Klammern).
  if ((!NON_INTERACTIVE)); then
    local input
    ask "Container-ID" "$CTID" input
    while ! validate_ctid "$input"; do
      ask "Container-ID" "$CTID" input
    done
    CTID="$input"

    ask "CPU-Kerne" "$CPU" CPU
    ask "RAM in MB (min. 512)" "$RAM" RAM
    ask "Disk in GB (min. 4)" "$DISK" DISK

    if ask_yes_no "Unprivileged Container (empfohlen)?" y; then
      UNPRIV=1
    else
      UNPRIV=0
      msg_warn "Privileged Container: mehr Rechte im Host-Kernel. Nur wenn die App es zwingend braucht."
    fi

    ask "Statische IP (CIDR, leer = DHCP)" "$STATIC_IP" STATIC_IP
    if [[ -n "$STATIC_IP" ]]; then
      ask "Gateway" "$GATEWAY" GATEWAY
    fi
    ask "Root-Passwort für den Container (leer = generieren)" "$CT_PASSWORD" CT_PASSWORD
    [[ -n "$CT_PASSWORD" ]] || CT_PASSWORD=$(openssl rand -base64 12)
    ask "Admin-Passwort für die Web-UI (Benutzer admin, leer = generieren)" "$ADMIN_PASSWORD" ADMIN_PASSWORD
    validate_settings
  fi

  if [[ -z "$ADMIN_PASSWORD" ]]; then
    ADMIN_PASSWORD=$(generate_admin_password)
  fi

  select_storage
  select_template
  validate_ctid "$CTID" || exit 1
  create_container
  wait_for_container
  install_runtime
  local oc_version
  oc_version=$(resolve_version)
  run_app_install_inner "$oc_version"
  install_config_file
  write_admin_env
  install_admin_ui
  setup_service
  pct exec "$CTID" -- systemctl restart "$SERVICE_NAME" "$ADMIN_SERVICE"
  verify
  summary
}

main "$@"
