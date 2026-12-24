#!/usr/bin/env bash
# =============================================================================
#  Mock-Harness für OpenCanaryServer
#  Testet den Installer gegen gemockte Proxmox-Befehle (pct, pvesh, pvesm,
#  pveam, qm, curl, dpkg, openssl) – ohne echten Container anzulegen.
#  Prüft zusätzlich: bash -n, innere Heredoc-Skripte, ShellCheck (falls da),
#  Unit-Datei, Konfigurationsdownload, Summary-URLs, Fehlerkette.
#
#  Aufruf: bash harness/run.sh
# =============================================================================
set -uo pipefail

REPO="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)"
SCRIPT="$REPO/install/opencanary.sh"
UNIT="$REPO/deploy/opencanary.service"
CONF="$REPO/deploy/opencanary.conf"

if [[ $EUID -ne 0 ]]; then
  exec unshare -rm bash "$0" "$@"
fi

PASS=0
FAIL=0
FAILED=""
OUT=""
ERR=""
RC=0

pass() { PASS=$((PASS + 1)); printf '  \033[32mok\033[0m   %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); FAILED+="  - $1"$'\n'; printf '  \033[31mFAIL\033[0m %s\n' "$1"; }
check_eq() {
  local label=$1 got=$2 want=$3
  if [[ "$got" == "$want" ]]; then pass "$label"; else fail "$label (got: '${got}', want: '${want}')"; fi
}
check_contains() {
  local label=$1 hay=$2 needle=$3
  if [[ "$hay" == *"$needle"* ]]; then pass "$label"; else fail "$label (fehlt: '${needle}')"; fi
}
check_not_contains() {
  local label=$1 hay=$2 needle=$3
  if [[ "$hay" != *"$needle"* ]]; then pass "$label"; else fail "$label (unerwartet: '${needle}')"; fi
}

MKROOT="$(mktemp -d /tmp/oc-harness.XXXXXX)"
BIN="$MKROOT/bin"
mkdir -p "$BIN"
cleanup() {
  if [[ "${HARNESS_KEEP:-0}" == "1" ]]; then echo "HARNESS_KEEP=1 – behalten: $MKROOT"; else rm -rf "$MKROOT"; fi
}
trap cleanup EXIT

# ── Mocks schreiben ──────────────────────────────────────────────────────────
cat > "$BIN/sleep" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

cat > "$BIN/dpkg" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "--print-architecture" ]]; then
  cat "${HARNESS_STATE}/arch" 2>/dev/null || echo amd64
  exit 0
fi
exec /usr/bin/dpkg "$@"
EOF

cat > "$BIN/openssl" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "rand" ]]; then echo "TestPassw0rdX"; exit 0; fi
exit 0
EOF

cat > "$BIN/pvesh" <<'EOF'
#!/usr/bin/env bash
S="${HARNESS_STATE:?}"
if [[ "${1:-}" == "get" && "${2:-}" == "/cluster/nextid" ]]; then
  cat "$S/nextid" 2>/dev/null || echo 130
  exit 0
fi
exit 1
EOF

cat > "$BIN/pvesm" <<'EOF'
#!/usr/bin/env bash
S="${HARNESS_STATE:?}"
if [[ "${1:-}" == "status" ]]; then
  cat "$S/pvesm.txt"
  exit 0
fi
exit 1
EOF

cat > "$BIN/qm" <<'EOF'
#!/usr/bin/env bash
S="${HARNESS_STATE:?}"
if [[ "${1:-}" == "status" ]]; then
  if [[ -f "$S/qm/${2:-}" ]]; then echo "status: running"; exit 0; else exit 255; fi
elif [[ "${1:-}" == "list" ]]; then
  echo "      VMID NAME                 STATUS     MEM(MB)    BOOTDISK(GB) PID"
  exit 0
fi
exit 0
EOF

cat > "$BIN/pveam" <<'EOF'
#!/usr/bin/env bash
S="${HARNESS_STATE:?}"
case "${1:-}" in
  update) exit 0 ;;
  available)
    grep -E '^system' "$S/pveam.txt" 2>/dev/null || true
    exit 0 ;;
  list)
    echo "NAME                                                         SIZE"
    while read -r _sec name; do
      [[ -n "${name:-}" ]] && echo "local:vztmpl/${name}   123.93MB"
    done < "$S/pveam.txt"
    exit 0 ;;
  download) exit 0 ;;
  *) exit 0 ;;
esac
EOF

cat > "$BIN/curl" <<'EOF'
#!/usr/bin/env bash
set -uo pipefail
S="${HARNESS_STATE:?}"
out=""; wfmt=""; url=""; auth=""
args=("$@"); i=0
while ((i < ${#args[@]})); do
  a="${args[$i]}"
  case "$a" in
    -o) i=$((i + 1)); out="${args[$i]:-}" ;;
    -w) i=$((i + 1)); wfmt="${args[$i]:-}" ;;
    -u) i=$((i + 1)); auth="${args[$i]:-}" ;;
    --retry|--retry-delay|--max-time) i=$((i + 1)) ;;
    http://*|https://*) url="$a" ;;
    *) : ;;
  esac
  i=$((i + 1))
done
printf '%s\n' "${args[*]}" >> "$S/curl.log"

if [[ "$url" == *"pypi.org/pypi/opencanary/json"* ]]; then
  printf '{"info":{"version":"%s"}}' "${MOCK_OPENCANARY_VERSION:-0.9.10}"
  exit 0
fi

if [[ "$url" == *"/deploy/"* ]]; then
  rel="${url#*/deploy/}"
  src="$HARNESS_REPO/deploy/$rel"
  if [[ -f "$src" ]]; then
    if [[ -n "$out" && "$out" != "/dev/null" ]]; then
      cp "$src" "$out"
    else
      cat "$src"
    fi
    exit 0
  fi
fi

emit_body_code() {
  local body="$1" code="$2"
  if [[ -n "$out" && "$out" != "/dev/null" ]]; then
    printf '%s' "$body" > "$out"
  fi
  if [[ "$wfmt" == *$'\n'* ]]; then
    printf '%s\n%s' "$body" "$code"
  elif [[ "$wfmt" == *"%{http_code}"* ]]; then
    printf '%s' "$code"
  else
    printf '%s' "$body"
  fi
}

if [[ "$url" =~ ^http://10\.120\.1\.150:([0-9]+)(/.*)?$ ]]; then
  port="${BASH_REMATCH[1]}"
  path="${BASH_REMATCH[2]:-/}"
  if [[ "$port" != "80" ]]; then
    if [[ "$path" == "/health" ]]; then
      emit_body_code '{"status": "ok"}' 200
    elif [[ "$path" == "/api/status"* ]]; then
      if [[ -n "$auth" ]]; then
        emit_body_code '{"ok": true, "service": "active", "version": "0.9.10", "stats": {"total": 3}}' 200
      else
        emit_body_code '{"error": "unauthorized"}' 401
      fi
    elif [[ "$path" == "/" || "$path" == "/index.html" ]]; then
      emit_body_code '<!DOCTYPE html><html><head><title>OpenCanary Admin</title></head><body>OpenCanary Admin Login</body></html>' 200
    else
      emit_body_code '{"error": "not_found"}' 404
    fi
    exit 0
  fi
  emit_body_code '<html><title>Synology RackStation - DemoSite</title><body>Synology DiskStation</body></html>' 200
  exit 0
fi

if [[ "$url" == http://10.120.1.150* || "$url" == http://127.0.0.1* ]]; then
  emit_body_code '<html><title>Synology RackStation - DemoSite</title><body>Synology DiskStation</body></html>' 200
  exit 0
fi

if [[ -n "$out" && "$out" != "/dev/null" ]]; then
  : > "$out"
fi
if [[ "$wfmt" == *$'\n'* ]]; then printf 'OK\n200'; elif [[ "$wfmt" == *"%{http_code}"* ]]; then printf '200'; fi
exit 0
EOF

cat > "$BIN/pct" <<'EOF'
#!/usr/bin/env bash
set -uo pipefail
S="${HARNESS_STATE:?}"
cmd="${1:-}"; shift || true
log() { printf '%s\n' "$*" >> "$S/pct.log"; }

tcp_ports="21 22 23 80 443 1433 3306 3389 5900 6379 8080 9418 27017"
udp_ports="69 123 5060"

case "$cmd" in
  list)
    printf 'VMID       Status     Lock         Name\n'
    for d in "$S"/ct/*; do
      [[ -d "$d" ]] || continue
      id=$(basename "$d")
      st=$(cat "$d/state" 2>/dev/null || echo running)
      hn=$(awk -F': *' '/^hostname:/{print $2; exit}' "$d/config" 2>/dev/null || echo "")
      printf '%-10s %-10s %-12s %s\n' "$id" "$st" "" "$hn"
    done
    exit 0 ;;
  status)
    id="${1:-}"; d="$S/ct/$id"
    if [[ -d "$d" ]]; then echo "status: $(cat "$d/state" 2>/dev/null || echo running)"; exit 0; else exit 255; fi ;;
  config)
    id="${1:-}"; cat "$S/ct/$id/config" 2>/dev/null || exit 255; exit 0 ;;
  create)
    if [[ "${PCT_CREATE_FAIL:-0}" == "1" ]]; then echo "mock pct create failure" >&2; exit 1; fi
    id="$1"; shift
    log "create $id $*"
    d="$S/ct/$id"; mkdir -p "$d/fs"
    printf '%s\n' "$*" > "$d/args"
    {
      echo "hostname: opencanary"
      while (($#)); do
        case "$1" in
          --hostname) echo "hostname: $2"; shift ;;
          --onboot) echo "onboot: $2"; shift ;;
          --unprivileged) echo "unprivileged: $2"; shift ;;
          --rootfs) echo "rootfs: $2"; shift ;;
          --net0) echo "net0: $2"; shift ;;
          --features) echo "features: $2"; shift ;;
          --memory) echo "memory: $2"; shift ;;
        esac
        shift
      done
    } > "$d/config"
    echo running > "$d/state"
    exit 0 ;;
  set)
    id="$1"; shift; log "set $id $*"
    d="$S/ct/$id"
    if [[ "${1:-}" == "--onboot" && -f "$d/config" ]]; then
      sed -i "s/^onboot:.*/onboot: ${2:-1}/" "$d/config" 2>/dev/null || true
    fi
    exit 0 ;;
  start)
    id="$1"; echo running > "$S/ct/$id/state"; log "start $id"; exit 0 ;;
  stop)
    id="$1"; echo stopped > "$S/ct/$id/state"; log "stop $id"; exit 0 ;;
  reboot)
    log "reboot $1"; exit 0 ;;
  destroy)
    id="$1"; log "destroy $id ${*:2}"; rm -rf "${S:?}/ct/$id"; exit 0 ;;
  exec)
    id="$1"; shift; [[ "${1:-}" == "--" ]] && shift
    log "exec $id $*"
    d="$S/ct/$id"
    [[ -d "$d" ]] || { echo "CT $id existiert nicht" >&2; exit 1; }
    fs="$d/fs"

    if [[ "$*" == "env DEBIAN_FRONTEND=noninteractive bash -s"* ]]; then
      inner_tmp="$(mktemp)"
      cat > "$inner_tmp"
      { echo "### exec $id $*"; cat "$inner_tmp"; echo "### end"; } >> "$S/inner.log"
      # Argumente nach dem bash-"--" auswerten (App-Install: Version, User, Dir)
      ver=""; user=""; idir=""
      seen=0; n=0
      for a in "$@"; do
        if ((seen)); then
          n=$((n + 1))
          case "$n" in 1) ver="$a" ;; 2) user="$a" ;; 3) idir="$a" ;; esac
        elif [[ "$a" == "--" ]]; then
          seen=1
        fi
      done
      if [[ "$ver" =~ ^[0-9] && "$user" == "opencanary" && "$idir" == "/opt/opencanary" ]]; then
        mkdir -p "$fs/opt/opencanary/venv/bin" "$fs/var/lib/opencanary/ssh" "$fs/var/log/opencanary" "$fs/etc/opencanaryd" "$fs/etc/ssl/opencanary"
        printf '%s\n' "$ver" > "$fs/opt/opencanary/VERSION"
        : > "$fs/opt/opencanary/venv/bin/opencanaryd"
        : > "$fs/var/log/opencanary/opencanary.log"
        printf 'MOCKCERT\n' > "$fs/etc/ssl/opencanary/opencanary.pem"
        printf 'MOCKKEY\n' > "$fs/etc/ssl/opencanary/opencanary.key"
      fi
      rm -f "$inner_tmp"
      exit 0
    fi

    case "$*" in
      "ip -4 -o addr show dev eth0"*)
        echo "2: eth0    inet $(cat "$S/ip" 2>/dev/null || echo 10.120.1.150)/24 brd 10.120.1.255 scope global eth0" ;;
      "test -f "*)
        p="$3"
        [[ -n "$p" && -e "$fs$p" ]] && exit 0 || exit 1 ;;
      "tee "*)
        dest="${@: -1}"
        mkdir -p "$fs$(dirname "$dest")"
        cat > "$fs$dest" ;;
      "chown "*|"chmod "*) exit 0 ;;
      *"systemctl is-active --quiet opencanary"*)
        [[ "$(cat "$d/state")" == running ]] && exit 0 || exit 3 ;;
      *"systemctl is-active opencanary"*)
        if [[ "$(cat "$d/state")" == running ]]; then echo active; exit 0; else echo inactive; exit 3; fi ;;
      *"systemctl restart opencanary"*|*"systemctl start opencanary"*|*"systemctl daemon-reload"*|*"systemctl enable opencanary"*)
        exit 0 ;;
      *"systemctl status"*|*"journalctl"*)
        echo "mock diag" ;;
      "cat /opt/opencanary/VERSION")
        cat "$fs/opt/opencanary/VERSION" 2>/dev/null || { echo "0.0.0"; exit 0; } ;;
      "cat /etc/opencanaryd/admin.env")
        cat "$fs/etc/opencanaryd/admin.env" 2>/dev/null || exit 1 ;;
      *"http.port"*)
        echo "80" ;;
      "sha256sum /etc/opencanaryd/opencanary.conf")
        [[ -e "$fs/etc/opencanaryd/opencanary.conf" ]] || exit 1
        hash=$(sha256sum "$fs/etc/opencanaryd/opencanary.conf" | awk '{print $1}')
        echo "${hash}  /etc/opencanaryd/opencanary.conf" ;;
      "ss -ltnH")
        for p in $tcp_ports; do echo "LISTEN 0 32 0.0.0.0:${p} 0.0.0.0:*"; done ;;
      "ss -lunH")
        for p in $udp_ports; do echo "UNCONN 0 0 0.0.0.0:${p} 0.0.0.0:*"; done ;;
      "ss -ltnup")
        for p in $tcp_ports; do echo "tcp LISTEN 0 32 0.0.0.0:${p} 0.0.0.0:*"; done
        for p in $udp_ports; do echo "udp UNCONN 0 0 0.0.0.0:${p} 0.0.0.0:*"; done ;;
      "ps -eo user:32=,args=")
        echo "opencanary /opt/opencanary/venv/bin/python /opt/opencanary/venv/bin/twistd -noy /opt/opencanary/venv/bin/opencanary.tac --pidfile /var/run/opencanaryd.pid --uid=opencanary --gid=opencanary" ;;
      "tail -n 1 /var/log/opencanary/opencanary.log")
        echo '{"local_time_adjusted": "2026-12-23 14:00:00.000000", "logtype": 3000, "src_host": "10.120.1.50", "dst_port": 80}' ;;
      *"wc -l"*)
        echo "3" ;;
      *"tail -n "*)
        echo '{"logtype": 1001, "logdata": {"msg": "mock"}}' ;;
      *) : ;;
    esac
    exit 0 ;;
  *) exit 0 ;;
esac
EOF

chmod +x "$BIN"/*

# ── Fixtures ─────────────────────────────────────────────────────────────────
new_state() {
  export HARNESS_STATE
  HARNESS_STATE=$(mktemp -d "$MKROOT/state.XXXXXX")
  mkdir -p "$HARNESS_STATE/home" "$HARNESS_STATE/ct" "$HARNESS_STATE/qm"
  {
    echo "Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %"
    echo "local             dir     active        71126168        43654720        23812696   61.38%"
    echo "local-lvm     lvmthin     active       165195776       122872618        42323157   74.38%"
  } > "$HARNESS_STATE/pvesm.txt"
  cat > "$HARNESS_STATE/pveam.txt" <<'EOF'
system          debian-12-standard_12.12-1_amd64.tar.zst
system          debian-13-standard_13.6-1_amd64.tar.zst
system          debian-13-standard_13.6-1_arm64.tar.zst
EOF
  echo amd64 > "$HARNESS_STATE/arch"
  echo 130 > "$HARNESS_STATE/nextid"
  echo 10.120.1.150 > "$HARNESS_STATE/ip"
  : > "$HARNESS_STATE/pct.log"
  : > "$HARNESS_STATE/curl.log"
  : > "$HARNESS_STATE/inner.log"
}

make_ct() { # <id> <hostname> [version]
  local id=$1 hn=$2 ver=${3:-0.9.9}
  local d="$HARNESS_STATE/ct/$id"
  mkdir -p "$d/fs/opt/opencanary/venv/bin" "$d/fs/etc/opencanaryd"
  : > "$d/fs/opt/opencanary/venv/bin/opencanaryd"
  echo "$ver" > "$d/fs/opt/opencanary/VERSION"
  cp "$CONF" "$d/fs/etc/opencanaryd/opencanary.conf"
  printf 'ADMIN_USER=admin\nADMIN_PASSWORD=AdminPass123\n' > "$d/fs/etc/opencanaryd/admin.env"
  cat > "$d/config" <<EOF
hostname: ${hn}
onboot: 1
unprivileged: 1
rootfs: local:subvol-${id}-disk-0,size=4G
net0: name=eth0,bridge=vmbr0,ip=dhcp
features: nesting=1,keyctl=1
EOF
  echo running > "$d/state"
}

run_sh() {
  OUT=$(env -i PATH="$BIN:/usr/bin:/bin" HOME="$HARNESS_STATE/home" LC_ALL=C \
    HARNESS_STATE="$HARNESS_STATE" HARNESS_REPO="$REPO" \
    CTID="${CTID:-}" CPU="${CPU:-}" RAM="${RAM:-}" DISK="${DISK:-}" UNPRIV="${UNPRIV:-}" \
    BRIDGE="${BRIDGE:-}" STATIC_IP="${STATIC_IP:-}" GATEWAY="${GATEWAY:-}" \
    CT_PASSWORD="${CT_PASSWORD:-}" STORAGE="${STORAGE:-}" \
    TEMPLATE_STORAGE="${TEMPLATE_STORAGE:-}" OPENCANARY_VERSION="${OPENCANARY_VERSION:-}" \
    ADMIN_PORT="${ADMIN_PORT:-}" ADMIN_PASSWORD="${ADMIN_PASSWORD:-}" \
    MOCK_OPENCANARY_VERSION="${MOCK_OPENCANARY_VERSION:-0.9.10}" \
    PCT_CREATE_FAIL="${PCT_CREATE_FAIL:-0}" \
    bash "$SCRIPT" "$@" 2>"$HARNESS_STATE/err")
  RC=$?
  ERR=$(cat "$HARNESS_STATE/err")
}

# Wie der veröffentlichte One-Liner: bash -c "$(wget ...)" "$@"
run_bash_c() {
  OUT=$(env -i PATH="$BIN:/usr/bin:/bin" HOME="$HARNESS_STATE/home" LC_ALL=C \
    HARNESS_STATE="$HARNESS_STATE" HARNESS_REPO="$REPO" \
    CTID="${CTID:-}" CPU="${CPU:-}" RAM="${RAM:-}" DISK="${DISK:-}" UNPRIV="${UNPRIV:-}" \
    BRIDGE="${BRIDGE:-}" STATIC_IP="${STATIC_IP:-}" GATEWAY="${GATEWAY:-}" \
    CT_PASSWORD="${CT_PASSWORD:-}" STORAGE="${STORAGE:-}" \
    TEMPLATE_STORAGE="${TEMPLATE_STORAGE:-}" OPENCANARY_VERSION="${OPENCANARY_VERSION:-}" \
    ADMIN_PORT="${ADMIN_PORT:-}" ADMIN_PASSWORD="${ADMIN_PASSWORD:-}" \
    MOCK_OPENCANARY_VERSION="${MOCK_OPENCANARY_VERSION:-0.9.10}" \
    bash -c "$(cat "$SCRIPT")" "$@" 2>"$HARNESS_STATE/err")
  RC=$?
  ERR=$(cat "$HARNESS_STATE/err")
}

# ── Statische Checks ─────────────────────────────────────────────────────────
echo "== Statische Checks =="
if bash -n "$SCRIPT"; then pass "bash -n install/opencanary.sh"; else fail "bash -n install/opencanary.sh"; fi
if command -v shellcheck >/dev/null 2>&1; then
  if shellcheck -S warning "$SCRIPT"; then pass "shellcheck -S warning sauber"; else fail "shellcheck -S warning"; fi
else
  echo "  skip shellcheck (nicht installiert)"
fi
check_contains "deploy-Unit: ExecStart opencanaryd --dev" "$(cat "$UNIT")" "ExecStart=/opt/opencanary/venv/bin/opencanaryd --dev --uid=opencanary --gid=opencanary"
check_contains "deploy-Unit: Restart=always" "$(cat "$UNIT")" "Restart=always"
check_contains "deploy-Unit: ExecStartPre PID-Cleanup" "$(cat "$UNIT")" "ExecStartPre=-/bin/rm -f /var/run/opencanaryd.pid"
check_not_contains "deploy-Unit: kein User=root" "$(cat "$UNIT")" "User=root"
check_contains "deploy-conf: http.enabled" "$(cat "$CONF")" '"http.enabled": true'
check_contains "deploy-conf: RotatingFileHandler" "$(cat "$CONF")" '"class": "logging.handlers.RotatingFileHandler"'
if python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert "logger" in d' "$CONF" 2>/dev/null; then
  pass "deploy-conf: gültiges JSON"
else
  fail "deploy-conf: ungültiges JSON"
fi
ADMIN_UNIT="$REPO/deploy/opencanary-admin.service"
check_contains "Admin-Unit: ExecStart python3" "$(cat "$ADMIN_UNIT")" "ExecStart=/usr/bin/python3 /opt/opencanary/admin/opencanary_admin.py"
check_contains "Admin-Unit: Port-Platzhalter" "$(cat "$ADMIN_UNIT")" "--port __ADMIN_PORT__"
check_contains "Admin-Unit: User opencanary" "$(cat "$ADMIN_UNIT")" "User=opencanary"
check_contains "Admin-Unit: Restart=always" "$(cat "$ADMIN_UNIT")" "Restart=always"
check_not_contains "Admin-Unit: kein User=root" "$(cat "$ADMIN_UNIT")" "User=root"
if python3 -c 'import ast,sys; ast.parse(open(sys.argv[1]).read())' "$REPO/deploy/admin/opencanary_admin.py" 2>/dev/null; then
  pass "Admin-Backend: Python-Syntax OK"
else
  fail "Admin-Backend: Python-Syntax"
fi
check_contains "Admin-Backend: HEAD unterstützt" "$(cat "$REPO/deploy/admin/opencanary_admin.py")" "def do_HEAD"
check_contains "Admin-Backend: Redis-Fehler-Summary" "$(cat "$REPO/deploy/admin/opencanary_admin.py")" "Fehler:"
for f in deploy/admin/static/index.html deploy/admin/static/app.js deploy/admin/static/style.css deploy/admin/static/manifest.webmanifest deploy/admin/static/sw.js deploy/admin/static/icons/favicon.svg deploy/admin/static/icons/icon-192.png deploy/admin/static/icons/icon-512.png deploy/admin/static/icons/icon-512-maskable.png deploy/admin/static/icons/apple-touch-icon-180.png; do
  if [[ -s "$REPO/$f" ]]; then pass "Admin-Datei vorhanden: $f"; else fail "Admin-Datei fehlt/leer: $f"; fi
done

# Innere Heredoc-Skripte syntaktisch prüfen
INNER_DIR="$MKROOT/inner"; mkdir -p "$INNER_DIR"
awk -v out="$INNER_DIR" '
  /<<.INNER./ { n++; f = out "/inner-" n ".sh"; inb = 1; next }
  inb && /^INNER$/ { close(f); inb = 0; next }
  inb { print > f }
' "$SCRIPT"
n_inner=$(find "$INNER_DIR" -name 'inner-*.sh' | wc -l)
check_eq "2 innere Heredoc-Skripte gefunden" "$n_inner" "2"
inner_ok=1
for f in "$INNER_DIR"/inner-*.sh; do
  if ! bash -n "$f"; then inner_ok=0; fi
done
if ((inner_ok)); then pass "bash -n aller inneren Skripte"; else fail "bash -n eines inneren Skripts"; fi

# ── Testfälle ────────────────────────────────────────────────────────────────
echo "== Hilfe / Argumente / Root-Check =="
new_state
run_sh --help
check_eq "--help Exit 0" "$RC" "0"
check_contains "--help zeigt Optionen" "$OUT" "--uninstall"
check_contains "--help zeigt Umgebungsvariablen" "$OUT" "OPENCANARY_VERSION"
check_contains "--help nennt fehlende Web-UI" "$OUT" "KEINE Web-UI"

new_state
run_sh --bogus
check_eq "unbekannte Option Exit 1" "$RC" "1"
check_contains "unbekannte Option Meldung" "$ERR" "Unbekannte Option: --bogus"

if command -v setpriv >/dev/null 2>&1 && setpriv --reuid=65534 --regid=65534 --clear-groups true 2>/dev/null; then
  cp "$SCRIPT" "$MKROOT/script-copy.sh"; chmod 755 "$MKROOT" "$MKROOT/script-copy.sh"
  setpriv --reuid=65534 --regid=65534 --clear-groups \
    env -i PATH="$BIN:/usr/bin:/bin" bash "$MKROOT/script-copy.sh" --status >"$MKROOT/nonroot.out" 2>&1
  rc=$?
  check_eq "Nicht-root wird abgelehnt (Exit 1)" "$rc" "1"
  check_contains "Nicht-root-Meldung" "$(cat "$MKROOT/nonroot.out")" "Bitte als root"
else
  echo "  skip Nicht-root-Test (setpriv/Uid-Mapping in dieser Sandbox nicht verfügbar)"
fi

echo "== Fresh Install (non-interactive, Defaults) =="
new_state
run_sh --non-interactive
check_eq "Fresh-Install Exit 0" "$RC" "0"
ctargs=$(cat "$HARNESS_STATE/ct/130/args" 2>/dev/null || true)
check_contains "create: Template debian-13 amd64" "$ctargs" "local:vztmpl/debian-13-standard_13.6-1_amd64.tar.zst"
check_contains "create: hostname" "$ctargs" "--hostname opencanary"
check_contains "create: cores 1" "$ctargs" "--cores 1"
check_contains "create: memory 1024" "$ctargs" "--memory 1024"
check_contains "create: swap 1024" "$ctargs" "--swap 1024"
check_contains "create: rootfs local:4 (thin-Reserve beachtet)" "$ctargs" "--rootfs local:4"
check_contains "create: unprivileged 1" "$ctargs" "--unprivileged 1"
check_contains "create: Features nesting+keyctl" "$ctargs" "--features nesting=1,keyctl=1"
check_contains "create: onboot 1" "$ctargs" "--onboot 1"
check_contains "create: start 1" "$ctargs" "--start 1"
check_contains "create: DHCP net0" "$ctargs" "name=eth0,bridge=vmbr0,ip=dhcp"
check_contains "create: Beschreibung ASCII-URL" "$ctargs" "--description OpenCanary - https://github.com/HatchetMan111/OpenCanaryServer"
check_contains "create: pct set onboot 1 explizit" "$(cat "$HARNESS_STATE/pct.log")" "set 130 --onboot 1"

unit=$(cat "$HARNESS_STATE/ct/130/fs/etc/systemd/system/opencanary.service" 2>/dev/null || true)
check_contains "Unit: ExecStart opencanaryd --dev" "$unit" "ExecStart=/opt/opencanary/venv/bin/opencanaryd --dev --uid=opencanary --gid=opencanary"
check_contains "Unit: Restart=always" "$unit" "Restart=always"
check_contains "Unit: ProtectHome" "$unit" "ProtectHome=true"
admin_unit=$(cat "$HARNESS_STATE/ct/130/fs/etc/systemd/system/opencanary-admin.service" 2>/dev/null || true)
check_contains "Admin-Unit: Port 8081 eingesetzt" "$admin_unit" "--port 8081"
check_not_contains "Admin-Unit: kein Platzhalter mehr" "$admin_unit" "__ADMIN_PORT__"
check_contains "Admin-Unit: User opencanary" "$admin_unit" "User=opencanary"
if [[ -s "$HARNESS_STATE/ct/130/fs/opt/opencanary/admin/opencanary_admin.py" ]]; then pass "Admin-Datei im CT: opencanary_admin.py"; else fail "Admin-Datei im CT: opencanary_admin.py"; fi
for f in static/index.html static/app.js static/style.css static/manifest.webmanifest static/sw.js static/icons/favicon.svg static/icons/icon-192.png static/icons/icon-512.png static/icons/icon-512-maskable.png static/icons/apple-touch-icon-180.png; do
  if [[ -s "$HARNESS_STATE/ct/130/fs/opt/opencanary/admin/$f" ]]; then pass "Admin-Datei im CT: $f"; else fail "Admin-Datei im CT: $f"; fi
done
admin_env=$(cat "$HARNESS_STATE/ct/130/fs/etc/opencanaryd/admin.env" 2>/dev/null || true)
check_contains "Admin-Env: Benutzer admin" "$admin_env" "ADMIN_USER=admin"
check_contains "Admin-Env: generiertes Passwort" "$admin_env" "ADMIN_PASSWORD=TestPassw0rdX"

cfg=$(cat "$HARNESS_STATE/ct/130/fs/etc/opencanaryd/opencanary.conf" 2>/dev/null || true)
check_contains "Config: node_id" "$cfg" '"device.node_id": "opencanary-1"'
check_contains "Config: HTTP Port 80" "$cfg" '"http.port": 80'
check_contains "Config: SSH enabled" "$cfg" '"ssh.enabled": true'
check_contains "Config: Logger RotatingFileHandler" "$cfg" 'RotatingFileHandler'
check_contains "Config: Logdatei" "$cfg" '/var/log/opencanary/opencanary.log'
check_contains "Config: SSH-Key-Pfad" "$cfg" '/var/lib/opencanary/ssh'

inner=$(cat "$HARNESS_STATE/inner.log")
check_contains "Inner: apt-Paketliste inkl. python3-venv" "$inner" "python3-venv"
check_contains "Inner: venv-Anlage" "$inner" "python3 -m venv"
check_contains "Inner: pip install opencanary" "$inner" 'pip install --quiet --no-cache-dir --upgrade "opencanary==${VERSION}"'
check_not_contains "Inner: kein Setuptools-Upgrade gegen Pin" "$inner" "upgrade pip setuptools wheel"
check_contains "Inner: Dienstbenutzer opencanary" "$inner" "useradd --system"
check_contains "Inner: TLS-Zertifikat" "$inner" "openssl req -x509"
check_contains "Inner: ssh.socket stoppen+maskieren" "$inner" "systemctl mask"
check_contains "Inner: ssh.socket in Unit-Liste" "$inner" "ssh.socket ssh.service sshd-keygen.service"
check_contains "Inner: postfix stoppen" "$inner" "systemctl disable --now postfix.service"

curl_log=$(cat "$HARNESS_STATE/curl.log")
check_contains "Curl: PyPI-Version" "$curl_log" "pypi.org/pypi/opencanary/json"
check_contains "Curl: Config-Download vom Repo" "$curl_log" "/deploy/opencanary.conf"
check_contains "Curl: Unit-Download vom Repo" "$curl_log" "/deploy/opencanary.service"
check_contains "Curl: HTTP-Köder-Check" "$curl_log" "http://10.120.1.150:80/"
check_contains "Curl: Admin-Backend-Download" "$curl_log" "/deploy/admin/opencanary_admin.py"
check_contains "Curl: Admin-Unit-Download" "$curl_log" "/deploy/opencanary-admin.service"
check_contains "Curl: Admin-Health-Check" "$curl_log" "http://10.120.1.150:8081/health"
check_contains "Curl: Admin-API-Check mit Login" "$curl_log" "-u admin:TestPassw0rdX"

plog=$(cat "$HARNESS_STATE/pct.log")
check_contains "pct: daemon-reload" "$plog" "systemctl daemon-reload"
check_contains "pct: enable opencanary" "$plog" "systemctl enable opencanary"
check_contains "pct: enable opencanary-admin" "$plog" "systemctl enable opencanary-admin"
check_contains "pct: restart beide Services" "$plog" "systemctl restart opencanary opencanary-admin"

check_contains "Summary: Version 0.9.10" "$OUT" "Version 0.9.10"
check_contains "Summary: HTTP-Köder-URL" "$OUT" "http://10.120.1.150:80/"
check_contains "Summary: Admin-Zugang-Block am Ende" "$OUT" "Admin-Zugang (direkt anmelden)"
check_contains "Summary: Admin-Web-UI-URL" "$OUT" "http://10.120.1.150:8081/"
check_contains "Summary: Admin-Login admin + Passwort" "$OUT" "Admin-Login : Benutzer admin / Passwort TestPassw0rdX"
check_contains "Summary: SSH-Hinweis" "$OUT" "kein echter SSH-Server"
check_contains "Summary: Update-URL mit RAW_URL" "$OUT" "raw.githubusercontent.com/HatchetMan111/OpenCanaryServer/main/install/opencanary.sh"
check_contains "Summary: Status-Kommando" "$OUT" "-- --status"
check_contains "Summary: Entfernen-Kommando" "$OUT" "-- --uninstall --yes"
check_contains "Verify: Service aktiv" "$OUT" "Service opencanary ist aktiv"
check_contains "Verify: HTTP-Köder 200" "$OUT" "HTTP-Köder: GET http://10.120.1.150:80/ -> 200"
check_contains "Verify: alle Köder-Ports" "$OUT" "Alle 13 TCP- und 3 UDP-Köder-Ports lauschen"
check_contains "Verify: Logging-Event" "$OUT" "Logging: HTTP-Ereignis (logtype 3000)"
check_contains "Verify: Privilegien-Drop" "$OUT" "läuft als Dienstuser opencanary"
check_contains "Verify: Admin-UI-Service aktiv" "$OUT" "Admin-UI-Service opencanary-admin ist aktiv"
check_contains "Verify: Admin-UI Health 200" "$OUT" "Admin-UI: GET http://10.120.1.150:8081/health -> 200"
check_contains "Verify: Admin-UI Login-Seite" "$OUT" "Admin-UI Login-Seite erreichbar"
check_contains "Verify: Admin-UI API 401" "$OUT" "Admin-UI API ohne Login blockiert (HTTP 401)"
check_contains "Verify: Admin-UI Login OK" "$OUT" "Admin-UI Login (admin) OK, Dienststatus active"

echo "== One-Liner-Formen (bash -c, \$0-Fallback, --, Copy-Paste-Zitat) =="
new_state
make_ct 125 opencanary 0.9.9
run_bash_c -- --update --non-interactive
check_eq "bash -c '...' -- --update → Exit 0" "$RC" "0"
check_contains "bash -c -- --update: Summary" "$OUT" "erfolgreich aktualisiert"
check_contains "bash -c -- --update: CT 125" "$OUT" "CTID       : 125"
check_contains "Update: Konfiguration erhalten" "$OUT" "Konfiguration erhalten (SHA-256"
check_contains "Update: alte Konfig nicht überschrieben" "$(cat "$HARNESS_STATE/ct/125/fs/etc/opencanaryd/opencanary.conf")" '"http.port": 80'

new_state
make_ct 125 opencanary 0.9.9
run_bash_c --id 125 --non-interactive
check_eq "bash -c '...' --id 125 (ohne --, \$0-Fallback) → Exit 0" "$RC" "0"
check_contains "\$0-Fallback: CT 125 aktualisiert" "$OUT" "CTID       : 125"
check_contains "\$0-Fallback: Summary" "$OUT" "erfolgreich aktualisiert"

new_state
make_ct 125 opencanary 0.9.9
run_bash_c -- --status '"'
check_eq "bash -c '...' -- --status mit Copy-Paste-Zitat → Exit 0" "$RC" "0"
check_contains "Copy-Paste-Zitat: Status CTID" "$OUT" "CTID         : 125"

new_state
run_bash_c -- --non-interactive
check_eq "bash -c '...' -- --non-interactive (Fresh) → Exit 0" "$RC" "0"
check_contains "bash -c Fresh: CT 130 erstellt" "$(cat "$HARNESS_STATE/pct.log")" "create 130 "
check_contains "bash -c Fresh: Summary" "$OUT" "http://10.120.1.150:80/"

echo "== Custom-Parameter + Thin-Pool-Wahl =="
new_state
{
  echo "Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %"
  echo "local             dir     active        71126168        60000000        11126168   84.38%"
  echo "local-lvm     lvmthin     active       165195776        50000000       104857600   30.00%"
} > "$HARNESS_STATE/pvesm.txt"
CTID=140 CPU=2 RAM=2048 DISK=8 OPENCANARY_VERSION=0.9.9 ADMIN_PORT=8090 run_sh --non-interactive
check_eq "Custom-Install Exit 0" "$RC" "0"
ctargs=$(cat "$HARNESS_STATE/ct/140/args" 2>/dev/null || true)
check_contains "Custom: rootfs local-lvm:8 (Thin-Pool bevorzugt)" "$ctargs" "--rootfs local-lvm:8"
check_contains "Custom: memory 2048" "$ctargs" "--memory 2048"
check_contains "Custom: cores 2" "$ctargs" "--cores 2"
check_contains "Custom: Version 0.9.9 angepinnt" "$(cat "$HARNESS_STATE/ct/140/fs/opt/opencanary/VERSION" 2>/dev/null || true)" "0.9.9"
check_contains "Custom: innerer Install mit Version 0.9.9" "$(cat "$HARNESS_STATE/inner.log")" "bash -s -- 0.9.9 opencanary /opt/opencanary"
check_contains "Custom: Summary Version 0.9.9" "$OUT" "Version 0.9.9"
check_contains "Custom: Summary Storage local-lvm" "$OUT" "(local-lvm)"
check_contains "Custom: Admin-Unit Port 8090" "$(cat "$HARNESS_STATE/ct/140/fs/etc/systemd/system/opencanary-admin.service" 2>/dev/null || true)" "--port 8090"
check_contains "Custom: Admin-Summary URL Port 8090" "$OUT" "http://10.120.1.150:8090/"
check_not_contains "Custom: keine PyPI-Abfrage bei Pin" "$(cat "$HARNESS_STATE/curl.log")" "pypi.org/pypi/opencanary/json"

echo "== Static IP / Gateway =="
new_state
CTID=141 STATIC_IP=192.168.50.20/24 GATEWAY=192.168.50.1 run_sh --non-interactive
check_eq "Static-IP Exit 0" "$RC" "0"
check_contains "Static-IP: net0 mit ip+gw" "$(cat "$HARNESS_STATE/ct/141/args" 2>/dev/null || true)" "name=eth0,bridge=vmbr0,ip=192.168.50.20/24,gw=192.168.50.1"

echo "== Validierung =="
new_state; RAM=256 run_sh --non-interactive
check_eq "RAM < 512 → Exit 1" "$RC" "1"
check_contains "RAM-Meldung" "$ERR" "RAM muss zwischen 512"
check_not_contains "RAM-Fehler legt keinen CT an" "$(cat "$HARNESS_STATE/pct.log")" "create "

new_state; CPU=0 run_sh --non-interactive
check_eq "CPU 0 → Exit 1" "$RC" "1"
check_contains "CPU-Meldung" "$ERR" "CPU muss zwischen 1 und 64"

new_state; DISK=2 run_sh --non-interactive
check_eq "DISK 2 → Exit 1" "$RC" "1"
check_contains "DISK-Meldung" "$ERR" "DISK muss zwischen 4"

new_state; RAM=1024 STORAGE=gibtsnicht run_sh --non-interactive
check_eq "STORAGE unbekannt → Exit 1" "$RC" "1"
check_contains "STORAGE-Meldung" "$ERR" "existiert nicht"

new_state; ADMIN_PORT=8080 run_sh --non-interactive
check_eq "ADMIN_PORT 8080 (Köder-Port) → Exit 1" "$RC" "1"
check_contains "ADMIN_PORT-Kollision Meldung" "$ERR" "kollidiert mit Köder-Port 8080"
check_not_contains "ADMIN_PORT-Fehler legt keinen CT an" "$(cat "$HARNESS_STATE/pct.log")" "create "
new_state; ADMIN_PORT=70000 run_sh --non-interactive
check_eq "ADMIN_PORT 70000 → Exit 1" "$RC" "1"
check_contains "ADMIN_PORT-Bereichsmeldung" "$ERR" "ADMIN_PORT muss zwischen 1024 und 65535"

new_state; CTID=142 STATIC_IP=192.168.50.20/24 run_sh --non-interactive
check_eq "STATIC_IP ohne GATEWAY → Exit 1" "$RC" "1"
check_contains "Gateway-Meldung" "$ERR" "GATEWAY fehlt"

new_state; echo running > "$HARNESS_STATE/qm/124"; CTID=124 run_sh --non-interactive
check_eq "Belegte VM-ID → Exit 1" "$RC" "1"
check_contains "Belegte ID-Meldung" "$ERR" "bereits belegt"

new_state
{
  echo "Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %"
  echo "local             dir     active        71126168        68000000         3112616   95.38%"
  echo "local-lvm     lvmthin     active       165195776       135000000        30195776   81.72%"
} > "$HARNESS_STATE/pvesm.txt"
run_sh --non-interactive
check_eq "Kein Storage mit Reserve → Exit 1" "$RC" "1"
check_contains "Storage-Reserve-Meldung" "$ERR" "Kein Storage hat genug freien Platz"

new_state
echo "system          debian-13-standard_13.6-1_arm64.tar.zst" > "$HARNESS_STATE/pveam.txt"
run_sh --non-interactive
check_eq "Kein Template für Architektur → Exit 1" "$RC" "1"
check_contains "Template-Architektur-Meldung" "$ERR" "für Architektur amd64"

echo "== Fehlerkette =="
new_state
PCT_CREATE_FAIL=1 run_sh --non-interactive
check_eq "pct create Fehler → Exit ungleich 0" "$([[ $RC -ne 0 ]] && echo 1 || echo 0)" "1"
check_contains "Fehlerkette: FEHLER-Block" "$ERR" "==================== FEHLER ===================="
check_contains "Fehlerkette: Phase Container-Erstellung" "$ERR" "Phase     : Container-Erstellung"
check_contains "Fehlerkette: Befehl pct create" "$ERR" "pct create"
check_contains "Fehlerkette: CTID" "$ERR" "CTID      : 130"
check_contains "Fehlerkette: mock-Fehlermeldung" "$ERR" "mock pct create failure"
check_contains "Fehlerkette: --debug-Tipp" "$ERR" "--debug"

echo "== Idempotenz: bestehende Installation wird erkannt =="
new_state
make_ct 125 opencanary 0.9.9
run_sh --non-interactive
check_eq "Auto-Detect bestehender CT → Exit 0" "$RC" "0"
check_not_contains "Auto-Detect legt keinen neuen CT an" "$(cat "$HARNESS_STATE/pct.log")" "create "
check_contains "Auto-Detect aktualisiert CT 125" "$(cat "$HARNESS_STATE/pct.log")" "exec 125"
check_contains "Auto-Detect Summary CTID 125" "$OUT" "CTID       : 125"
check_contains "Auto-Detect Summary aktualisiert" "$OUT" "erfolgreich aktualisiert"
check_contains "Auto-Detect: Warnung" "$OUT" "Bestehende OpenCanary-Installation gefunden: CT 125"

new_state
make_ct 125 opencanary 0.9.9
CTID=125 run_sh --non-interactive
check_eq "CTID=125 (belegt) → Update Exit 0" "$RC" "0"
check_not_contains "CTID=125: kein create" "$(cat "$HARNESS_STATE/pct.log")" "create "
check_contains "CTID=125: Summary" "$OUT" "CTID       : 125"

new_state
make_ct 126 fremdapp 0.9.9
CTID=126 run_sh --non-interactive
check_eq "Fremder CT (CTID=126) → Exit 1" "$RC" "1"
check_contains "Fremder CT Meldung" "$ERR" "gehört nicht zu OpenCanary"
check_not_contains "Fremder CT: kein create" "$(cat "$HARNESS_STATE/pct.log")" "create "

new_state
run_sh --update --non-interactive
check_eq "--update ohne bestehenden CT → Exit 1" "$RC" "1"
check_contains "--update-Meldung" "$ERR" "Kein bestehender OpenCanary-CT"

new_state
make_ct 125 opencanary 0.9.9
echo stopped > "$HARNESS_STATE/ct/125/state"
run_sh --update --id 125 --non-interactive
check_eq "--update --id 125 (gestoppt) → Exit 0" "$RC" "0"
check_contains "--update startet gestoppten CT" "$(cat "$HARNESS_STATE/pct.log")" "start 125"
check_contains "--update Summary" "$OUT" "CTID       : 125"
check_contains "--update: neue Version geschrieben" "$(cat "$HARNESS_STATE/ct/125/fs/opt/opencanary/VERSION" 2>/dev/null)" "0.9.10"
check_contains "--update: Summary zeigt aktualisiert" "$OUT" "erfolgreich aktualisiert"
check_contains "--update: Konfiguration erhalten" "$OUT" "Konfiguration erhalten"
check_contains "--update: bestehende Admin-Creds erhalten" "$OUT" "Admin-Login : Benutzer admin / Passwort AdminPass123"
check_contains "--update: Admin-Env unverändert" "$(cat "$HARNESS_STATE/ct/125/fs/etc/opencanaryd/admin.env" 2>/dev/null || true)" "ADMIN_PASSWORD=AdminPass123"
check_contains "--update: Admin-Unit neu geschrieben" "$(cat "$HARNESS_STATE/ct/125/fs/etc/systemd/system/opencanary-admin.service" 2>/dev/null || true)" "--port 8081"

echo "== Status =="
new_state
make_ct 125 opencanary 0.9.10
run_sh --status --non-interactive
check_eq "--status Exit 0" "$RC" "0"
check_contains "--status CTID" "$OUT" "CTID         : 125"
check_contains "--status Service active" "$OUT" "Service      : active"
check_contains "--status Version" "$OUT" "Version      : 0.9.10"
check_contains "--status HTTP-Köder-URL" "$OUT" "HTTP-Köder   : http://10.120.1.150:80/"
check_contains "--status HTTP 200" "$OUT" "HTTP-Status  : 200 (Fake-NAS-Login)"
check_contains "--status Admin-UI" "$OUT" "Admin-UI     : http://10.120.1.150:8081/ (Service: active)"
check_contains "--status Admin-Status" "$OUT" "Admin-Status : 200"
check_contains "--status Admin-Login" "$OUT" "Admin-Login  : Benutzer admin / Passwort AdminPass123"
check_contains "--status Log-Events" "$OUT" "Log-Events   : 3"
check_contains "--status Letztes Event" "$OUT" "logtype=3000"
check_contains "--status onboot" "$OUT" "onboot: 1"

new_state
run_sh --status --non-interactive
check_eq "--status ohne Installation → Exit 1" "$RC" "1"
check_contains "--status ohne Installation Meldung" "$ERR" "Keine OpenCanary-Installation gefunden"

echo "== Uninstall =="
new_state
make_ct 125 opencanary 0.9.10
run_sh --uninstall --yes --non-interactive
check_eq "--uninstall --yes Exit 0" "$RC" "0"
plog=$(cat "$HARNESS_STATE/pct.log")
check_contains "--uninstall stoppt CT" "$plog" "stop 125"
check_contains "--uninstall zerstört CT mit --purge" "$plog" "destroy 125 --purge"
if [[ ! -d "$HARNESS_STATE/ct/125" ]]; then pass "--uninstall entfernt CT"; else fail "--uninstall entfernt CT"; fi

new_state
make_ct 125 opencanary 0.9.10
run_sh --uninstall --non-interactive
check_eq "--uninstall ohne --yes (non-interactive) → Exit 1" "$RC" "1"
check_contains "--uninstall ohne --yes Meldung" "$ERR" "braucht --yes"
check_not_contains "--uninstall ohne --yes: kein destroy" "$(cat "$HARNESS_STATE/pct.log")" "destroy "
if [[ -d "$HARNESS_STATE/ct/125" ]]; then pass "--uninstall ohne --yes lässt CT stehen"; else fail "--uninstall ohne --yes lässt CT stehen"; fi

new_state
make_ct 126 fremdapp 0.9.10
CTID=126 run_sh --uninstall --yes --non-interactive
check_eq "--uninstall fremder CT → Exit 1" "$RC" "1"
check_contains "--uninstall fremder CT Meldung" "$ERR" "gehört nicht zu OpenCanary"
check_not_contains "--uninstall fremder CT: kein destroy" "$(cat "$HARNESS_STATE/pct.log")" "destroy "

echo "== Versions-Auflösung von PyPI =="
new_state
MOCK_OPENCANARY_VERSION=0.9.99 run_sh --non-interactive
check_eq "PyPI-Version Exit 0" "$RC" "0"
check_contains "PyPI-Version übernommen" "$(cat "$HARNESS_STATE/ct/130/fs/opt/opencanary/VERSION" 2>/dev/null || true)" "0.9.99"
check_contains "PyPI-Version im Summary" "$OUT" "Version 0.9.99"

# ── Ergebnis ─────────────────────────────────────────────────────────────────
echo
echo "=============================================="
printf 'Bestanden: %d   Fehlgeschlagen: %d\n' "$PASS" "$FAIL"
if ((FAIL > 0)); then
  printf 'Fehlgeschlagene Tests:\n%s' "$FAILED"
  exit 1
fi
echo "Alle Harness-Tests grün."
