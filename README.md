# 🐤 OpenCanary – Proxmox VE One-Liner Installer

Ein-Klick-Installer für [OpenCanary](https://github.com/thinkst/opencanary) (BSD-3-Clause, Thinkst) auf **Proxmox VE** als **Debian-13-LXC** (unprivileged).

OpenCanary ist ein **Multi-Protokoll-Netzwerk-Honeypot** (Low-Interaction): Es startet gefälschte Dienste auf typischen Ports und schreibt jede Interaktion als JSON-Zeile in ein Log – ideal als Frühwarnsystem für Portscans, Login-Versuche und laterale Bewegung im eigenen Netz.

Zusätzlich installiert der Ein-Klick-Installer eine **passwortgeschützte Admin-Web-UI** (Port **8081**) mit Status, Köder-Diensten und Live-Log-Ansicht. Die Zugangsdaten (`admin` + Passwort) stehen am Ende der Installations-Ausgabe.

![Vorschaubild der OpenCanary Admin-Web-UI](docs/preview.png)

<details>
<summary>📱 Mobile Ansicht (390×844)</summary>

![Mobile Ansicht der OpenCanary Admin-Web-UI](docs/preview-mobile.png)

</details>

---

## So funktioniert es (Architektur & Ablauf)

OpenCanary ist **kein vollwertiger Serverdienst**, sondern eine Falle: Auf den Köder-Ports lauschen absichtlich einfache, gefälschte Dienste. Wer sich verbindet, bekommt ein plausibles Banner oder eine Login-Maske – dahinter existiert nichts. Jede Interaktion wird als JSON-Event protokolliert. Die Admin-Web-UI ist ein separater, nur lesender Dienst, der dieselbe Config und dasselbe Log auswertet.

```text
Angreifer / Scanner im LAN
  │
  ├─ TCP 21, 22, 23, 80, 443, 1433, 3306, 3389, 5900, 6379, 8080, 9418, 27017
  ├─ UDP 69, 123, 5060
  │        │
  │        ▼
  │  opencanary.service
  │  opencanaryd --dev --uid=opencanary --gid=opencanary
  │  (startet als root, bindet Ports < 1024, droppt dann auf User opencanary)
  │        │  JSON-Event pro Interaktion
  │        ▼
  │  /var/log/opencanary/opencanary.log   (JSONL, Rotation 5 × 10 MB)
  │        ├──────────────► optionale Alerts (Webhook/Slack/Teams/E-Mail in opencanary.conf)
  │        ▼
  └─ :8081  opencanary-admin.service  (Python-Stdlib, User opencanary)
       ├─ Login: admin + Passwort aus /etc/opencanaryd/admin.env
       ├─ GET /api/status   → Dienststatus, Kennzahlen, Köder-Dienste aus der Config
       ├─ GET /api/events   → neueste Events aus dem aktuellen Log (API max. 500, UI 200)
       └─ Browser: Admin-Web-UI (responsive, PWA-Shell, online-only)
```

### Die vier Bausteine

| Baustein | Was er tut | Was er nicht tut |
|---|---|---|
| `opencanary.service` | Startet die gefälschten Twisted-Dienste auf 13 TCP- und 3 UDP-Ports, schreibt JSON-Events ins Log | Echte Dienste bereitstellen, Angriffe blockieren, Dateien/Shells anbieten |
| `/var/log/opencanary/opencanary.log` | Eine JSON-Zeile pro Event (`src_host`, `src_port`, `dst_port`, `logtype`, `logdata`, `utc_time`) | Alte Dateien in der UI anzeigen (Rotation `.log.1` … `.log.5` nur per CLI) |
| `opencanary-admin.service` | Liefert Admin-Web-UI + JSON-API auf `ADMIN_PORT` (Standard 8081), liest Config und Log, prüft Login | Config ändern, Dienste starten/stoppen, Logs löschen oder Root-Rechte nutzen |
| Admin-Web-UI im Browser | Zeigt Status, Kennzahlen, Köder-Dienste und Ereignisse; Suche/Typ-Filter im Browser; Auto-Refresh alle 5 s | Daten schreiben, Offline-Daten anzeigen, echte Dienste verwalten |

### Vom Klick bis zum Event

1. **Installation:** Der Installer legt den LXC an, installiert OpenCanary im venv, schreibt Config, `admin.env` und beide systemd-Units. `opencanary.service` startet als root, bindet die Ports < 1024 und wechselt danach per Twisted `--uid/--gid` auf den Benutzer `opencanary`. `opencanary-admin.service` startet danach als Benutzer `opencanary` (nicht root). Im Container wird die Zeitzone `Europe/Berlin` gesetzt.
2. **Start-Events:** OpenCanary schreibt beim Start Meldungen wie `Added service from class … to fake` und `Canary running!!!` als `logtype 1001` („Info“) ins Log. Sie zählen zu „Events gesamt“, haben aber keine Quell-IP; im Dashboard lassen sie sich über den Typ-Filter ausblenden.
3. **Köder-Interaktion:** Ein Scanner verbindet sich z. B. auf Port 22 oder ruft `http://<CT-IP>/index.html` ab. Der gefälschte Dienst antwortet so weit wie nötig und schreibt ein Event mit Quell-IP/Port, Ziel-Port, `logtype` und `logdata` (z. B. eingegebener Benutzer/Passwort bei Login-Masken). Es findet keine echte Anmeldung und keine Ausführung von Befehlen statt.
4. **Log & Admin-UI:** Die UI fragt beim Öffnen `/api/status` und `/api/events?limit=200` ab. Das Backend liest das **aktuelle** Logfile und cached es, bis sich `mtime` oder Größe ändert. Die UI zeigt die neuesten 200 Events; die Uhrzeiten werden aus `utc_time` in die lokale Browser-Zeitzone umgerechnet (`local_time_adjusted` im Log ist Berlin-Zeit). Statistiken beziehen sich auf alle gültigen JSON-Zeilen im aktuellen Logfile, „Quellen 24 h“ auf eindeutige `src_host`-Werte der letzten 24 Stunden.
5. **Auto-Refresh:** Alle 5 s werden die APIs neu abgefragt – nur wenn die Checkbox aktiv und der Browser-Tab sichtbar ist. Suche und Typ-Filter arbeiten rein im Browser auf den geladenen 200 Events.
6. **Alerts:** Unabhängig von der Admin-UI kann OpenCanary selbst weitere Handler (Webhook, Slack, Teams, E-Mail) in `opencanary.conf` ansprechen; diese laufen direkt beim Schreiben des Events.

### Zahlen in der Admin-UI richtig lesen

| Anzeige | Bedeutung / Grenze |
|---|---|
| **Events gesamt** | Alle gültigen JSON-Zeilen im **aktuellen** `/var/log/opencanary/opencanary.log` – inklusive Start-Info-Events; rotierte Dateien (`.log.1` … `.log.5`) zählen nicht mit |
| **Letzte 24 h** | Events mit parsebarem `utc_time` innerhalb der letzten 24 Stunden (UTC-Vergleich im Backend) |
| **Quellen 24 h** | Eindeutige, nicht-leere `src_host`-Werte in den letzten 24 h (Start-Info-Events haben keine Quelle) |
| **Dienst** | „Aktiv“/„Inaktiv“ + Hostname; das Backend sucht in `/proc/*/cmdline` nach einem Prozess mit `twistd` **und** `opencanary.tac` (kein systemctl-Aufruf) |
| **Köder-Dienste** | Anzahl der in `opencanary.conf` aktivierten Module; deaktivierte Module werden darunter aufgelistet |
| **Ereignisliste** | Die neuesten 200 Events (API-Limit max. 500); Suche/Filter wirken nur auf diese 200; Zusammenfassungen sind auf 800 Zeichen gekürzt |

### Was die Admin-UI bewusst nicht macht

- Sie ist **read-only**: Config ändern, Service neu starten, Ports freigeben oder Logs löschen geht nur über die auf dem Proxmox-Host gezeigten Befehle.
- Sie ist **online-only**: Ohne Verbindung wird nur die App-Shell mit einer klaren Offline-Meldung angezeigt; Events und Zugangsdaten werden nie offline gespeichert.
- Sie ersetzt **keine Firewall**: Port 8081 ist eine Management-Oberfläche mit Zugriff auf Angreifer-Logdaten und sollte nur aus Admin-Netzen erreichbar sein.
- Logdaten sind **von Angreifern beeinflussbar** (z. B. Benutzernamen/Passwörter in Login-Versuchen). Die UI rendert sie als Text, zeigt aber nur gekürzte Zusammenfassungen; vollständige JSON-Events stehen im Log.
- Der Login hat **kein Lockout** (nur eine kurze Verzögerung bei Fehlversuchen). Deshalb den Port nicht öffentlich erreichbar machen.

---

## Admin-Web-UI (Port 8081)

> **Nicht verwechseln:** Port **80** ist der **HTTP-Köder** (Fake-Synology-NAS-Login). Die echte Admin-Oberfläche läuft auf Port **8081** unter `http://<CT-IP>:8081/`.

- **Login:** Benutzer `admin` + Passwort (`ADMIN_PASSWORD`)
  - Interaktiv: Der Installer fragt nach dem Passwort (leer = automatisch generieren).
  - Nicht-interaktiv: `ADMIN_PASSWORD=...` setzen oder leer lassen → generiert ein zufälliges Passwort (16 Hex-Zeichen).
  - **Erfolgsmeldung am Ende** zeigt als hervorgehobenen Block `Admin-Zugang (direkt anmelden):`, `Admin-Web-UI: http://<IP>:8081/` und `Admin-Login : Benutzer admin / Passwort ...` direkt zur Anmeldung.
  - Gespeichert in `/etc/opencanaryd/admin.env` (`root:opencanary`, Modus `640`).
- **Dashboard:**
  - Kennzahlen: Events gesamt, letzte 24 h, eindeutige Quellen, Dienststatus, aktive Köder-Dienste
  - Köder-Dienste als Chips inkl. Port/Protokoll und deaktivierte Dienste
  - Ereignistabelle (Desktop) bzw. Karten (≤ 760 px) mit Suche, Typ-Filter, manuellem Aktualisieren und Auto-Refresh (5 s, abschaltbar)
  - Ereignisse werden als reiner Text gerendert (kein HTML/JavaScript aus Logdaten); Zeiten werden in die lokale Browser-Zeitzone umgerechnet
- **API:** `/health` (öffentlich), `/api/status`, `/api/events?limit=200`, `/api/login`, `/api/logout`; Session-Cookie (HttpOnly, SameSite=Lax, 12 h) und Basic Auth als Fallback
- **Betrieb:** eigener systemd-Service `opencanary-admin.service`, läuft als unprivilegierter Benutzer `opencanary`, reines Python-Stdlib-Backend (keine zusätzlichen Abhängigkeiten), Security-Header/CSP, statische Allowlist
- **Port ändern:** `ADMIN_PORT=8082` (1024–65535, darf nicht mit einem Köder-Port kollidieren; Standard `8081`)
- **Passwort ändern:**

```bash
printf 'ADMIN_USER=admin\nADMIN_PASSWORD=MeinNeuesPasswort\n' | pct exec <CTID> -- tee /etc/opencanaryd/admin.env >/dev/null
pct exec <CTID> -- chown root:opencanary /etc/opencanaryd/admin.env
pct exec <CTID> -- chmod 640 /etc/opencanaryd/admin.env
pct exec <CTID> -- systemctl restart opencanary-admin
```

Alternativ `/etc/opencanaryd/admin.env` löschen und `--update` mit `ADMIN_PASSWORD=...` (oder leer für neu generiert) ausführen. **`--update` behält bestehende Zugangsdaten und die OpenCanary-Konfiguration bei, solange `admin.env` vollständig ist**; ein mitgegebenes `ADMIN_PASSWORD` überschreibt eine vorhandene Datei nicht. Sitzungen liegen nur im RAM des Admin-Service: Nach Neustart/Reboot oder nach 12 Stunden ist eine neue Anmeldung nötig.

### PWA, Offline & HTTPS

Die Admin-UI ist eine **Online-only-Live-Überwachung** (kein Offline-Daten-Cache):

- **PWA-Bausteine:** Manifest (`OpenCanary Admin`, `display: standalone`, Icons 192/512/maskable), Apple-Touch-Icon 180×180, Favicon, `theme-color`, `viewport-fit=cover`, Service Worker `sw.js` mit App-Shell-Precache.
- **Offline:** Die App-Shell (HTML/CSS/JS/Icons) wird precacht; `/api/*` und `/health` werden **nie** gecacht. Offline-Neuladen zeigt eine klare „Keine Verbindung“-Ansicht mit Retry-Button (keine weiße Seite, keine Fake-Daten). Ist das Dashboard bereits offen und die Verbindung bricht weg, bleiben die zuletzt angezeigten Daten sichtbar und ein Offline-Banner erscheint; nach Wiederverbindung wird automatisch aktualisiert.
- **LAN-HTTP vs. HTTPS:** `http://<CT-IP>:8081` ist **kein Secure Context**. Dort funktionieren Manifest, Icons und iOS-Web-Clip („Zum Home-Bildschirm“), aber **kein Service Worker, kein Chrome-Install-Prompt und kein Offline-Cache**. Vollständige PWA-Installierbarkeit/Offline gibt es über HTTPS (z. B. Caddy/nginx mit interner CA, Tailscale) oder zum Testen über einen SSH-Tunnel auf `localhost`:

```bash
# Test über localhost (Secure Context, Service Worker/Offline aktiv)
ssh -N -L 18081:<CT-IP>:8081 root@<PROXMOX-HOST>
# → http://localhost:18081 im Browser öffnen
```

```caddyfile
# Beispiel Caddy-Reverse-Proxy mit interner CA
honeypot.example.lan {
    reverse_proxy <CT-IP>:8081
    tls internal
}
```

---

## One-Liner (auf dem Proxmox-Host als root)

```bash
bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenCanaryServer/main/install/opencanary.sh)"
```

Nicht-interaktiv (Automation, ohne `ADMIN_PASSWORD` wird ein Passwort generiert und in der Erfolgsmeldung ausgegeben):

```bash
CTID=150 CPU=1 RAM=1024 DISK=4 \
  bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenCanaryServer/main/install/opencanary.sh)" -- --non-interactive
```

Interaktiv fragt das Script nach Container-ID, CPU/RAM/Disk, unprivileged, optional statischer IP/Gateway, Root-Passwort für die Konsole (leer = generieren) und **Admin-Passwort für die Web-UI** (leer = generieren). Storage und Template werden nach Möglichkeit automatisch gewählt. Am Ende steht der Block **„Admin-Zugang (direkt anmelden)“** mit URL, Benutzer `admin` und Passwort.

Was das Script tut:

1. Prüft Root-Rechte, Storage (Thin-Pool mit Reserve, sonst `dir`/`lvm`), freie CT-ID und freien Platz
2. Lädt das passende Debian-13-Template (Arch-Filter `amd64`/`arm64`) und legt einen unprivileged LXC an (`onboot: 1`)
3. Installiert Python 3 + Build-Abhängigkeiten (venv, pip, OpenSSL, `jq`, `iproute2`)
4. Installiert OpenCanary in ein eigenes venv unter `/opt/opencanary/venv` (Version von PyPI, optional per `OPENCANARY_VERSION` gepinnt)
5. Legt Dienstuser `opencanary`, Verzeichnisse, selbstsigniertes TLS-Zertifikat und `/etc/opencanaryd/opencanary.conf` an
6. Installiert die systemd-Unit `opencanary.service` (startet als root, bindet Ports < 1024, droppt per `--uid/--gid` auf `opencanary`)
7. Legt Admin-Zugangsdaten an, installiert die Admin-Web-UI nach `/opt/opencanary/admin` und aktiviert `opencanary-admin.service` (Port 8081, Benutzer `opencanary`)
8. Verifiziert: Service aktiv, HTTP-Köder antwortet mit Fake-NAS-Login, **alle 13 TCP- und 3 UDP-Ports** lauschen, HTTP-Request landet als JSON-Event (`logtype 3000`) im Log, Prozess läuft als `opencanary`; Admin-UI: Service aktiv, `/health` 200, Login-Seite erreichbar, API ohne Login 401, Login mit `admin` + Passwort liefert `service: active`
9. Gibt Zusammenfassung mit Admin-Web-UI-URL, **Admin-Login (`admin` + Passwort)**, Ports, Log-Kommando, Config-Pfad, Update-/Status-/Entfernen-Befehlen aus

---

## Köder-Dienste (Standardkonfiguration)

| Dienst | Port | Protokoll | Verhalten |
|---|---|---|---|
| FTP | 21 | TCP | Login-Versuche/Banner |
| **SSH** | **22** | TCP | **Fake-SSH** (User/Passwort-Versuche, Keys) – **kein echter SSH-Server!** |
| Telnet | 23 | TCP | Login-Versuche |
| TFTP | 69 | UDP | Anfragen |
| HTTP | 80 | TCP | Fake-Synology-NAS-Login (`nasLogin`), Redirect `/` → `/index.html` |
| NTP | 123 | UDP | `monlist`-Anfragen |
| HTTPS | 443 | TCP | Fake-NAS-Login (selbstsigniertes Zertifikat) |
| MSSQL | 1433 | TCP | Login-Versuche |
| MySQL | 3306 | TCP | Login-Versuche |
| RDP | 3389 | TCP | Verbindungs-/Login-Versuche |
| SIP | 5060 | UDP | SIP-Anfragen (log-only) |
| VNC | 5900 | TCP | Version/Challenge |
| Redis | 6379 | TCP | Befehle/Logins |
| HTTP-Proxy | 8080 | TCP | Squid-Login-Maske |
| Git | 9418 | TCP | Clone-Anfragen |
| MongoDB | 27017 | TCP | Auth-Versuche |

**Bewusst deaktiviert** (im Config-File aktivierbar):

- `portscan` – braucht iptables/Kernel-Zugriff; in unprivileged LXC nicht sinnvoll (würde privilegierten CT oder VM erfordern)
- `smb` – braucht Samba-Installation
- `snmp`, `llmnr` – brauchen Scapy (`pip install 'opencanary[required-for-snmp]'` im venv) und UDP 161/5355
- `tcpbanner` – optionaler frei konfigurierbarer Banner-Port (Standard 8001)

Die Config liegt unter `/etc/opencanaryd/opencanary.conf` (JSON, `root:opencanary` 640). Nach Änderungen:

```bash
pct exec <CTID> -- systemctl restart opencanary
```

---

## Log ansehen & auswerten

Am komfortabelsten über die Admin-Web-UI (`http://<CT-IP>:8081/`). Alternativ per CLI auf dem Proxmox-Host:

```bash
# Live mitlesen (JSON hübsch formatiert)
pct exec <CTID> -- tail -n 50 -f /var/log/opencanary/opencanary.log | jq .

# Letzte 20 Events kompakt
pct exec <CTID> -- tail -n 20 /var/log/opencanary/opencanary.log | jq -c '{time:.local_time_adjusted,typ:.logtype,src:.src_host,dst:.dst_port,data:.logdata}'
```

Beispiel-Event (HTTP-GET auf Port 80):

```json
{"dst_host":"", "dst_port":80, "local_time":"2026-12-23 12:46:11.614220", "local_time_adjusted":"2026-12-23 13:46:11.614254", "logdata":{"HOSTNAME":"10.120.1.150","PATH":"/index.html","SKIN":"nasLogin","USERAGENT":"curl/8.5.0"}, "logtype":3000, "node_id":"opencanary-1", "src_host":"10.120.1.50", "src_port":58252, "utc_time":"2026-12-23 12:46:11.614246"}
```

- Logrotation: `RotatingFileHandler`, max. 10 MB pro Datei, 5 Backups (`/var/log/opencanary/opencanary.log.1` … `.5`)
- `src_host` ist die IP des Angreifers/Scanners, `logtype` die Ereignisart (z. B. `3000` = HTTP GET, `3001` = HTTP POST/Login, `4002` = SSH-Login-Versuch, `8001` = MySQL-Login)
- Der Köder-HTTP-Check des Installers erzeugt selbst ein Event von der Proxmox-Host-IP – praktisch als Funktionstest.

---

## Alerts konfigurieren (optional)

OpenCanary kann zusätzlich zu Datei/Syslog z. B. per **Webhook**, **Slack**, **Teams** oder **E-Mail (SMTP)** alarmieren. Einfach einen weiteren Handler in `/etc/opencanaryd/opencanary.conf` unter `logger.kwargs.handlers` ergänzen und `opencanary` neu starten.

**Webhook (generisches JSON):**

```json
"webhook": {
  "class": "opencanary.logger.WebhookHandler",
  "url": "http://192.168.1.10:8785/api/alerts",
  "method": "POST",
  "data": {"message": "%(message)s"},
  "status_code": 200
}
```

**Slack/Teams:** `"class": "opencanary.logger.SlackHandler"` bzw. `"opencanary.logger.TeamsHandler"` mit `"webhook_url"`.  
**E-Mail:** `"class": "logging.handlers.SMTPHandler"` mit `mailhost`, `fromaddr`, `toaddrs`, `subject` (Details siehe Upstream-Doku `docs/alerts/email.rst`).  
**Wichtig:** Alerts enthalten die komplette JSON-Zeile – keine echten Zugangsdaten in den Honeypot legen (Honeycreds sind Köder, keine produktiven Logins).

---

## Ressourcen

| Lastprofil | vCPU | RAM | Disk |
|---|---|---|---|
| Standard (empfohlen) | 1 | 1024 MB | 4 GB |
| Mehr Logs/Auswertung parallel | 2 | 2048 MB | 8 GB |

Real getestet mit **1 vCPU / 1024 MB RAM / 4 GB Disk**. OpenCanary selbst ist sehr leichtgewichtig; der Platzbedarf kommt überwiegend von Debian, Python-Build-Tools und venv.

---

## Bedienung

```bash
# Status (CT, Service, Ports, HTTP-Köder, Log-Events, Admin-UI + Zugangsdaten)
CTID=150 bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenCanaryServer/main/install/opencanary.sh)" -- --status

# Update (neueste Version von PyPI + Admin-UI-Dateien; Konfiguration und Admin-Zugangsdaten bleiben erhalten)
CTID=150 bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenCanaryServer/main/install/opencanary.sh)" -- --update

# Entfernen (fragt nach; nicht-interaktiv braucht --yes)
CTID=150 bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenCanaryServer/main/install/opencanary.sh)" -- --uninstall

# Konsole / Verwaltung (Port 22 ist der Fake-SSH-Dienst!)
pct enter 150

# Reboot-Test
pct reboot 150
```

Optionen: `--update`, `--status`, `--uninstall`, `--yes`, `--id <VMID>`, `--debug`, `--non-interactive`, `--help`.  
Umgebungsvariablen: `CTID CPU RAM DISK UNPRIV BRIDGE STATIC_IP GATEWAY STORAGE TEMPLATE_STORAGE CT_PASSWORD OPENCANARY_VERSION ADMIN_PORT ADMIN_PASSWORD`.

---

## Sicherheit & Netz

- **Isolieren:** eigenen LXC in separatem VLAN/DMZ betreiben, keine produktiven Dienste/Daten auf demselben Host, keine echten Zugangsdaten im Honeypot hinterlegen.
- **Admin-UI schützen:** Port 8081 ist eine Management-Oberfläche und enthält Angreifer-Logdaten. Nur aus vertrauenswürdigen Netzen (LAN/VPN) erreichbar machen; nicht ungeschützt ins Internet stellen. Über LAN-HTTP gehen Passwort und Session-Cookie im Klartext – für unsichere Netze HTTPS-Reverse-Proxy (Caddy/nginx) oder VPN nutzen. Hinter einem HTTPS-Proxy mit `X-Forwarded-Proto: https` setzt die UI das Session-Cookie mit `Secure`.
- **Admin-UI-Absicherung:** zufälliges Standardpasswort (16 Hex-Zeichen) bzw. eigenes Passwort, `admin.env` nur `root:opencanary 640`, Session-Cookie HttpOnly/SameSite=Lax (12 h), Basic-Auth-Fallback für Skripte, CSP ohne Inline-Skripte, statische Allowlist, Ereignisse werden ausschließlich per `textContent` gerendert, Backend läuft als `opencanary` (nicht root) und nutzt nur Python-Stdlib.
- **Kein echter SSH-Server:** Port 22 ist absichtlich der SSH-Köder. Administration ausschließlich über `pct enter <CTID>` auf dem Proxmox-Host; es ist keine SSH-Verwaltung im Container eingerichtet.
- **Erkennung, keine Abwehr:** OpenCanary verhindert keine Angriffe, es meldet nur. Es ist kein Ersatz für Firewall/IDS/EDR.
- **Rechte:** Dienst startet als root (Bindung der Ports < 1024) und droppt danach per Twisted `--uid/--gid` auf `opencanary`; Config ist `root:opencanary 640`. Der Installer prüft per `ps`, dass der Prozess als `opencanary` läuft.
- **Netzfreigabe:** Der LXC lauscht direkt im LAN (kein Port-Forwarding nötig). Für Zugriff aus dem Internet Ports bewusst und einzeln per Firewall freigeben – ein offener Honeypot zieht Bot-Traffic an (gewollt, aber Logs/Speicher im Blick behalten). Port 8081 nicht Teil der Köder-Freigaben.
- **Proxmox-Firewall:** Falls aktiviert, Köder-Ports (oder bewusst nur die gewünschten) im CT-Regelwerk freigeben; Admin-Port 8081 separat nur für Admin-Netze.
- **Backup/Snapshot:** Vor Änderungen an bestehenden CTs/VMs Snapshot/Backup des Proxmox-Hosts erwägen; der Installer fasst fremde CTs/VMs nicht an.

---

## Diagnose & Fehlerbehebung

Die meisten Probleme lassen sich in 30 Sekunden eingrenzen: Läuft der Container? Laufen beide Services? Lauschen die Ports? Antwortet der Köder? Antwortet die Admin-UI? Kommen Events im Log an?

### Schnellcheck: Läuft alles?

Auf dem Proxmox-Host ausführen (`<CTID>` und `<CT-IP>` ersetzen; die aktuelle IP nennt `--status`):

```bash
# 1. Container + beide Services (erwartet: running / active / active)
pct status <CTID>
pct exec <CTID> -- systemctl is-active opencanary opencanary-admin

# 2. Lauschende Ports (erwartet: 13 TCP-Köder + 8081, 3 UDP)
pct exec <CTID> -- ss -ltnup | grep -E ':(21|22|23|69|80|123|443|1433|3306|3389|5060|5900|6379|8080|8081|9418|27017)\b'

# 3. HTTP-Köder (erwartet: 200; "/" leitet zuerst per 302 auf /index.html um)
curl -sSL -o /dev/null -w 'HTTP-Köder: %{http_code}\n' http://<CT-IP>/
curl -sSL http://<CT-IP>/ | grep -o 'Synology\|DSM' | head -n 1

# 4. Admin-UI (erwartet: {"status":"ok"}, 401, ok:true + service:active)
curl -sS http://<CT-IP>:8081/health
curl -sS -o /dev/null -w 'API ohne Login: %{http_code}\n' http://<CT-IP>:8081/api/status
curl -sS -u 'admin:PASSWORT' http://<CT-IP>:8081/api/status | jq '{ok, service, stats}'

# 5. Letzte Events im Log (erwartet: JSON-Zeilen mit logtype/src/dst)
pct exec <CTID> -- sh -c "tail -n 3 /var/log/opencanary/opencanary.log | jq -c '{typ:.logtype,src:.src_host,dst:.dst_port}'"
```

Wenn ein Punkt abweicht: unten in der Symptom-Tabelle nachsehen. Für Detaildiagnose immer zuerst die Journals beider Services ansehen:

```bash
pct exec <CTID> -- systemctl status opencanary opencanary-admin --no-pager -l
pct exec <CTID> -- journalctl -u opencanary -n 100 --no-pager
pct exec <CTID> -- journalctl -u opencanary-admin -n 100 --no-pager
```

### Wenn der Installer abbricht

Das Setup-Script fängt Fehler ab und gibt am Ende einen Diagnoseblock aus:

```text
==================== FEHLER ====================
Exit-Code : 1
Zeile     : 597
Befehl    : ...
Phase     : Laufzeit (APT)
CTID      : 121
================================================
```

Danach folgen automatisch `systemctl status`/`journalctl` beider Services, `ss -ltnup` und die letzten 40 Zeilen des OpenCanary-Logs. Das ist die erste Stelle, an der man sieht, was schiefgelaufen ist.

- **Vollständiges Installationsprotokoll:** `/tmp/opencanary-install.log` auf dem Proxmox-Host (Modus `600`; enthält ggf. generierte Zugangsdaten → nicht öffentlich teilen, nach der Fehlersuche löschen).
- **Mehr Details:** Denselben One-Liner mit `--debug` (bzw. `-- --debug`) starten → kompletter Bash-Trace.
- **Harmlose Warnungen:** `perl: warning: Setting locale failed` vom Proxmox-SSH ist kein Installer-Fehler. Entscheidend sind Exit-Code ≠ 0 und Zeilen mit `[FAIL]`.
- **Raw-CDN-Lag:** `wget --no-cache` lädt das Script frisch; `raw.githubusercontent.com` kann nach einem Push trotzdem bis zu ~5 Minuten eine ältere Version ausliefern. Wenn eine Änderung „noch nicht da“ ist: kurz warten und erneut ausführen.

| Phase | Was dort passiert | Häufige Ursache / Lösung |
|---|---|---|
| Initialisierung | Root-, Storage-, CTID- und Parameterprüfung | Kein root; Storage voll; ungültiger `ADMIN_PORT`/Kollision mit Köder-Port; `CTID` schon belegt → anderes `--id`/`CTID` |
| Template | Debian-13-Template laden (Arch-Filter) | Kein Netz zu `download.proxmox.com`; `pveam update`; kein Platz im `TEMPLATE_STORAGE`; falsche Architektur |
| Container-Erstellung | `pct create` mit Rootfs/Netz | Storage voll; `vmbr0` existiert nicht; ungültige Disk/RAM-Angabe |
| Container-Start | LXC starten + auf Netz warten | Ressourcen-/Bridge-Problem; `pct start <CTID>` manuell testen |
| Laufzeit (APT) | Pakete installieren, Zeitzone setzen, sshd/postfix für Port 22 stoppen/maskieren | apt-Lock/Netzwerk-Timeout; Paketinstallation erneut versuchen |
| Konfiguration | `/etc/opencanaryd/opencanary.conf` schreiben + `Config.checkValues()` | Config ungültig oder Port doppelt belegt → Fehlermeldung aus `checkValues()` lesen |
| systemd-Service | Units herunterladen, Port einsetzen, aktivieren | Raw-Download der Unit fehlgeschlagen (Netz/CDN); Unit ungültig |
| Admin-Web-UI | Backend + Static-Dateien nach `/opt/opencanary/admin` | Download fehlgeschlagen (Netz/CDN), Datei zu klein/leer, `admin.env` nicht schreibbar |
| Verifikation | Service, Köder-Ports, HTTP-Köder, Log-Event, Benutzer-Drop, Admin-Health/Login prüfen | Konkrete `[FAIL]`-Zeile lesen: z. B. `Köder-Ports lauschen nicht: tcp/22`, `Kein HTTP-Ereignis im Log`, `Admin-UI Login/Status-API fehlgeschlagen` → Diagnoseblock darunter nutzen |
| Update | Version/Config-Hash prüfen, neu installieren, Credentials behalten | Keine bestehende Installation gefunden → `--id`; kein venv im CT; Netz/PyPI nicht erreichbar |
| Status / Deinstallation | CT automatisch finden (Hostname `opencanary`) | Mehrere/umbenannte CTs → `--id <CTID>`; Container existiert nicht |

### Symptom → Ursache → Lösung

| Symptom | Wahrscheinliche Ursache | Prüfung | Lösung |
|---|---|---|---|
| Installer: „Container … existiert bereits“ | CTID belegt oder bestehende Installation gefunden | `pct list`; Meldung im Installer lesen | Andere `CTID`/`--id` nutzen; bei bestehender Installation das angebotene Update bestätigen |
| Installer: zu wenig Platz / Thin-Pool-Reserve | Storage voll oder Reserve unterschritten | `pvesm status`; `df -h`; Meldung im Installer | Platz schaffen oder `STORAGE=<anderer-pool>` setzen |
| Installer: Template-Download/-Arch-Fehler | Kein Netz, kein `pveam update`, falsche Architektur oder `TEMPLATE_STORAGE` voll | `pveam update`; `pveam available --section system \| grep debian-13`; `pveam list local` | `pveam update`/Template manuell laden; `TEMPLATE_STORAGE` prüfen |
| `CannotListenError :22` / Port 22 fehlt / Fake-SSH startet nicht | Echter `sshd`/`ssh.socket` oder `postfix` aus dem Debian-Template belegt Port 22 | `pct exec <CTID> -- ss -ltnp 'sport = :22'`; `systemctl status ssh.socket ssh.service sshd-keygen.service postfix` | Siehe „Fall 1: Port-Konflikt (besonders Port 22)“ unten |
| `opencanary` ist `inactive` oder `activating (auto-restart)` | Config ungültig, Port belegt, Twisted-Fehler | `journalctl -u opencanary -n 100 --no-pager`; Config prüfen | Fehler beheben (Config/Port), dann `pct exec <CTID> -- systemctl restart opencanary` |
| Köder-Ports lauschen nicht (teilweise/alle) | Dienst nicht aktiv oder Modul in Config deaktiviert | `ss -ltnup` im CT; `jq` auf `opencanary.conf`; `/api/status` | Dienst starten; `*.enabled` in Config prüfen; Config validieren; neu starten |
| HTTP-Köder liefert 302 | Normal: `nasLogin`-Skin leitet `/` → `/index.html` um | `curl -sSI http://<CT-IP>/` zeigt `Location: /index.html` | `curl -L` nutzen oder direkt `/index.html` aufrufen |
| HTTP-Köder liefert 000 / Connection refused | Dienst aus, falsche IP, Port 80 belegt oder Firewall blockt | `ss -ltn` im CT; `pct status`; LAN-Test vom Host/Client | Dienst starten; aktuelle IP per `--status`; Firewall/VLAN prüfen; Portbelegung prüfen |
| Admin-UI nicht erreichbar (Connection refused/Timeout) | `opencanary-admin` aus, falscher Port, IP per DHCP gewechselt, Firewall blockt | `systemctl status opencanary-admin`; `journalctl -u opencanary-admin -n 50`; `ss -ltnp 'sport = :8081'`; `/health` | Siehe „Fall 2: Admin-UI startet nicht oder nicht erreichbar“ unten |
| Login schlägt fehl („Benutzername oder Passwort falsch“, API 401) | Passwort abweichend, Tippfehler, Session abgelaufen/Service neu gestartet | `pct exec <CTID> -- cat /etc/opencanaryd/admin.env`; `curl -u 'admin:PASSWORT' …/api/status` | Richtiges Passwort nutzen; `admin.env` korrigieren + `systemctl restart opencanary-admin`; nach Service-Neustart/Reboot neu einloggen |
| `opencanary-admin` startet nicht / Restart-Schleife | `ADMIN_PASSWORD` fehlt in `admin.env`, Static-Verzeichnis fehlt, Port 8081 belegt | `journalctl -u opencanary-admin -n 50 --no-pager` | `admin.env` neu schreiben (Fall 2); `--update`; anderen `ADMIN_PORT` setzen |
| Admin-UI zeigt „Dienst inaktiv“, obwohl OpenCanary läuft | Backend findet in `/proc/*/cmdline` keinen Prozess mit `twistd` **und** `opencanary.tac` (kurz nach Start oder abweichender Prozess) | `systemctl is-active opencanary`; `ps -eo user:32=,args= \| grep opencanary` | Kurz warten + aktualisieren; `systemctl restart opencanary opencanary-admin`; wenn dauerhaft: Journals prüfen |
| Dashboard leer / „Noch keine Ereignisse“ | Noch kein Köder-Traffic, Log leer/nicht beschreibbar, Filter aktiv | Köder mit `curl -L http://<CT-IP>/index.html` testen; Log prüfen; Filter/Suche leeren | Siehe „Fall 3: Keine Ereignisse“ unten; Typ-Filter auf „Alle Typen“, Suche leeren |
| Nur alte Events / Auto-Refresh aktualisiert nicht | Auto-Refresh-Checkbox aus, Tab im Hintergrund (Polling pausiert), Netzwerkfehler oder alter Service-Worker-Cache | Checkbox prüfen; Refresh-Button; Browser-Konsole/Netzwerk; `/api/events` direkt abfragen | Checkbox aktivieren, Tab sichtbar halten, manuell aktualisieren; Hard-Reload (Strg+Shift+R) bzw. Website-Daten leeren |
| „Events gesamt“ passt nicht zur Tabellenzahl | „Gesamt“ zählt alle Zeilen im aktuellen Log inkl. Start-Info; Tabelle zeigt nur neueste 200, ggf. gefiltert | `events-meta` lesen: „x von y Ereignissen · gesamt z“; Typ-Filter „Info“ | Erwartetes Verhalten; für ältere Events rotierte Logs per CLI lesen |
| UI zeigt „Keine Verbindung“ / Offline-Ansicht | Admin-Service aus, Container/Netz weg oder Browser offline; offline ist gewollt | `/health` von außen; `systemctl status opencanary-admin`; `pct status <CTID>` | Netz/Container/Service prüfen, „Erneut versuchen“; nach Rückkehr Seite neu laden |
| PWA-Installationsbutton fehlt / Offline auf dem Handy geht nicht | `http://<CT-IP>:8081` ist kein Secure Context → kein Service Worker | `window.isSecureContext`/`'serviceWorker' in navigator` in der Konsole; URL prüfen | HTTPS-Reverse-Proxy oder SSH-Tunnel `localhost` nutzen; iOS: „Zum Home-Bildschirm“ als Web Clip; siehe „Fall 5“ |
| Update übernimmt neues `ADMIN_PASSWORD` nicht | Bestehende, vollständige `admin.env` wird absichtlich erhalten | Update-Ausgabe: „Bestehende Admin-Web-UI-Zugangsdaten bleiben erhalten“ | Passwort per `tee` ändern + `systemctl restart opencanary-admin` oder `admin.env` löschen und `--update` mit neuem Passwort |
| Nach Reboot andere IP / Admin-UI nicht mehr unter alter IP | DHCP vergibt neue Adresse; `onboot: 1` ist gesetzt | `--status` zeigt aktuelle IP; `pct config <CTID> \| grep onboot` | Neue IP nutzen oder bei der Installation `STATIC_IP`/`GATEWAY` setzen |
| SSH-Login auf Port 22 schlägt fehl / falsches Banner | Port 22 ist absichtlich der Fake-SSH-Köder, kein echter SSH-Server | `ss -ltnp 'sport = :22'` zeigt `twistd`, nicht `sshd` | Verwaltung ausschließlich per `pct enter <CTID>` auf dem Proxmox-Host |
| `--status` braucht ~20 Sekunden | Normal: mehrere `pct exec`-Aufrufe und Auto-Detect über `pct list` | – | Abwarten; mit `--id <CTID>` lässt sich der CT gezielt adressieren |
| Alte Logs fehlen in der UI / Speicher voll | UI liest nur das aktuelle Log; Rotation auf 5 × 10 MB begrenzt | `pct exec <CTID> -- ls -lh /var/log/opencanary/`; `df -h` im CT | Rotierte Dateien `.log.1` … `.log.5` per CLI/`jq` auswerten; ggf. Platz schaffen |

### Fall 1: Port-Konflikt (besonders Port 22)

Das Proxmox-Debian-13-Template bringt `openssh-server` (`ssh.socket`/`ssh.service` auf Port 22) und `postfix` mit. Der Installer stoppt, deaktiviert und maskiert diese Dienste automatisch. Wenn Port 22 später wieder belegt ist:

```bash
# Wer hält den Port?
pct exec <CTID> -- ss -ltnp 'sport = :22'
pct exec <CTID> -- systemctl status ssh.socket ssh.service sshd-keygen.service postfix --no-pager -l

# Echten SSH-/Mail-Dienst stoppen, deaktivieren und maskieren (wie der Installer)
pct exec <CTID> -- sh -c 'for u in ssh.socket ssh.service sshd-keygen.service; do systemctl disable --now "$u" 2>/dev/null || true; systemctl mask "$u" 2>/dev/null || true; done; systemctl disable --now postfix.service 2>/dev/null || true'
pct exec <CTID> -- systemctl restart opencanary
```

Danach im `journalctl -u opencanary` prüfen, dass kein `CannotListenError` mehr auftritt, und mit `ss -ltnup` kontrollieren, dass der Port von `twistd`/OpenCanary gehalten wird. Andere belegte Köder-Ports genauso prüfen (`ss -ltnp 'sport = :PORT'`) und den störenden Dienst stoppen oder den Port in `/etc/opencanaryd/opencanary.conf` ändern.

### Fall 2: Admin-UI startet nicht oder ist nicht erreichbar

```bash
# Service-Zustand + Journal
pct exec <CTID> -- systemctl status opencanary-admin --no-pager -l
pct exec <CTID> -- journalctl -u opencanary-admin -n 80 --no-pager

# Lauscht der Port, und wo? (erwartet 0.0.0.0:8081 oder 0.0.0.0:<ADMIN_PORT>)
pct exec <CTID> -- ss -ltnp 'sport = :8081'

# Zugangsdaten und Erreichbarkeit prüfen
pct exec <CTID> -- cat /etc/opencanaryd/admin.env
curl -sS -i http://<CT-IP>:8081/health
curl -sS -u 'admin:PASSWORT' http://<CT-IP>:8081/api/status | jq '{ok, service, stats}'
```

Typische Ursachen und Fixes:

- **`ADMIN_PASSWORD fehlt in /etc/opencanaryd/admin.env`** im Journal: `admin.env` ist leer/unvollständig. Neu schreiben und Service neu starten:

```bash
printf 'ADMIN_USER=admin\nADMIN_PASSWORD=MeinNeuesPasswort\n' | pct exec <CTID> -- tee /etc/opencanaryd/admin.env >/dev/null
pct exec <CTID> -- chown root:opencanary /etc/opencanaryd/admin.env
pct exec <CTID> -- chmod 640 /etc/opencanaryd/admin.env
pct exec <CTID> -- systemctl restart opencanary-admin
```

- **`Address already in use`**: Ein anderer Prozess belegt den Admin-Port. Entweder diesen Prozess stoppen oder die Installation mit anderem Port neu ausrollen, z. B.:

```bash
ADMIN_PORT=8082 bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenCanaryServer/main/install/opencanary.sh)" -- --update
```

  Das Update schreibt die Unit mit dem neuen Port neu, `admin.env` bleibt erhalten.
- **`Static-Verzeichnis fehlt`**: Admin-Dateien fehlen → `--update` ausführen (lädt `/opt/opencanary/admin` neu).
- **Port lauscht nur auf `127.0.0.1`** statt `0.0.0.0`: Unit wurde manuell verändert → Unit per `--update` neu schreiben lassen.
- **Lokal im Host erreichbar, aus dem LAN nicht:** Proxmox-/CT-Firewall oder VLAN-Regeln prüfen; die Unit bindet standardmäßig auf `0.0.0.0`.
- **Login geht nicht, aber `/health` ist 200:** Passwort in `admin.env` mit dem eingegebenen vergleichen (Groß-/Kleinschreibung, keine Rand-Leerzeichen). Basic Auth direkt testen: `curl -sS -u 'admin:PASSWORT' http://<CT-IP>:8081/api/status`. Nach einem Neustart von `opencanary-admin` oder des CTs sind alle Sessions weg (Sitzungen liegen nur im RAM, 12 h Ablauf) → neu einloggen.
- **Passwort ändern/vergessen:** Entweder `admin.env` wie oben per `printf | tee` neu schreiben und `opencanary-admin` neu starten, oder `admin.env` löschen und `--update` mit neuem Passwort (ohne Angabe wird ein neues Zufallspasswort generiert und in der Erfolgsmeldung angezeigt):

```bash
pct exec <CTID> -- rm -f /etc/opencanaryd/admin.env
ADMIN_PASSWORD=MeinNeuesPasswort bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenCanaryServer/main/install/opencanary.sh)" -- --update
```

### Fall 3: Keine Ereignisse im Dashboard

```bash
# 1. Köder-Traffic erzeugen (HTTP-Köder, erwartet 200)
curl -sSL -o /dev/null -w '%{http_code}\n' http://<CT-IP>/index.html

# 2. Log direkt prüfen
pct exec <CTID> -- sh -c "tail -n 5 /var/log/opencanary/opencanary.log | jq -c '{typ:.logtype,src:.src_host,dst:.dst_port,data:.logdata}'"
pct exec <CTID> -- ls -lh /var/log/opencanary/

# 3. Config validieren
pct exec <CTID> -- /opt/opencanary/venv/bin/python -c 'from opencanary.config import Config; errs = Config().checkValues(); print(*errs, sep="\n") if errs else print("Config OK"); raise SystemExit(1 if errs else 0)'
```

- Wenn im Log neue Zeilen stehen, die UI aber leer wirkt: Suche leeren, Typ-Filter auf „Alle Typen“ stellen, Refresh klicken, Hard-Reload (Service-Worker-Cache).
- Wenn das Log leer bleibt: Läuft `opencanary`? `journalctl -u opencanary -n 100 --no-pager`; Ports offen? `ss -ltnup`; Logger-Config in `/etc/opencanaryd/opencanary.conf` prüfen (Standard: `PyLogger` mit `RotatingFileHandler` auf `/var/log/opencanary/opencanary.log`).
- Wenn nur „Info“-Events erscheinen (`Added service …`, `Canary running!!!`): Das sind Startmeldungen, keine Angriffe; sie zählen zu „Events gesamt“. Der Typ-Filter „Info“ blendet sie aus.
- Wenn ältere Events fehlen: Die UI liest nur das aktuelle Log; rotierte Dateien `.log.1` … `.log.5` per `jq` direkt ansehen:
  `pct exec <CTID> -- jq -c '{typ:.logtype,src:.src_host,dst:.dst_port}' /var/log/opencanary/opencanary.log.1 | head`

### Fall 4: Update, Reboot und IP-Wechsel

- **Update:** `--update` (per One-Liner) behält `opencanary.conf` und eine vollständige `admin.env`. Ein mitgegebenes `ADMIN_PASSWORD=...` wird **nicht** übernommen, solange `admin.env` existiert und lesbar ist. Neue Admin-UI-Dateien werden neu geladen, beide Services neu gestartet und verifiziert.
- **Update-Ausgabe prüfen:** „Konfiguration erhalten (SHA-256 … unverändert)“ und der abschließende Block „Admin-Zugang (direkt anmelden)“ mit Benutzer und Passwort.
- **Reboot:** Der CT hat `onboot: 1`; nach `pct reboot <CTID>` sollten beide Services wieder `active` sein. Prüfen mit dem Schnellcheck oben. Nach einem Reboot sind Admin-Sessions weg (neu einloggen).
- **IP-Wechsel (DHCP):** `--status` ermittelt die aktuelle IP und zeigt Admin-URL/Status/Zugangsdaten. Für feste Adressen bei der Installation `STATIC_IP=10.120.1.50/24 GATEWAY=10.120.1.1` setzen.
- **Kein Zugriff auf Port 22 nach Reboot?** So gewollt: Port 22 ist der Fake-SSH-Köder, kein `sshd`. Verwaltung per `pct enter <CTID>`.

### Fall 5: PWA, Offline und Zertifikate auf dem Handy

- **Installationsbutton fehlt / kein Service Worker:** `http://<CT-IP>:8081` ist kein Secure Context. Nutze einen HTTPS-Reverse-Proxy (Caddy/nginx mit interner CA, Tailscale) oder für Tests den SSH-Tunnel (`ssh -N -L 18081:<CT-IP>:8081 root@<PROXMOX-HOST>` → `http://localhost:18081`). iOS kann die Seite per „Zum Home-Bildschirm“ trotzdem als Web Clip ablegen; Offline-Cache gibt es dort aber nur mit HTTPS.
- **Alte UI nach Update:** Der Service Worker cached App-Shell-Dateien. Bei Problemen Hard-Reload (`Strg+Shift+R`) bzw. in den Browser-DevTools „Application → Storage → Clear site data“; der neue Service Worker lädt die App-Shell beim nächsten Laden neu.
- **Offline-Ansicht:** Gewollt ist eine klare „Keine Verbindung“-Meldung mit Retry, keine weißen Seiten und keine zwischengespeicherten API-Daten. Im bereits geöffneten Dashboard erscheint bei Verbindungsverlust ein Offline-Banner; nach Rückkehr wird automatisch aktualisiert.
- **HTTPS-Proxy:** Caddy setzt `X-Forwarded-Proto: https` automatisch; bei nginx explizit `proxy_set_header X-Forwarded-Proto $scheme;` setzen, damit das Session-Cookie das `Secure`-Flag bekommt.

### Sicherheitsprobleme erkennen

- **Port 8081 öffentlich erreichbar?** Sofort per Firewall/VLAN einschränken; Admin-Passwort ändern (Fall 2) und prüfen, wer Zugriff hatte. Die Admin-UI hat kein Lockout und schützt keine Konfiguration gegen Fehlbedienung.
- **LAN-HTTP:** Passwort und Session-Cookie gehen unverschlüsselt über das Netz; für fremde Netze HTTPS-Reverse-Proxy oder VPN nutzen.
- **Logs sind sensibel:** Login-Versuche enthalten von Angreifern eingegebene Benutzernamen/Passwörter im Klartext (`logdata`). Keine echten Zugangsdaten im Honeypot verwenden; Logs und `/etc/opencanaryd/admin.env` nicht öffentlich teilen.
- **Honeypot erkennt, wehrt nicht ab:** Bei auffälligem Traffic Logs auswerten und Netz/Firewall prüfen; OpenCanary blockiert nichts.

### Wenn nichts hilft

Diese Angaben sammeln (ohne Passwörter/`admin.env` zu veröffentlichen): `--status`-Ausgabe, `pct config <CTID>`, `systemctl status` + `journalctl` beider Services, `ss -ltnup`, letzte Logzeilen mit `jq`, Installer-Protokoll `/tmp/opencanary-install.log`. Damit lässt sich fast jeder Fall auf Container-, Service-, Config-, Port- oder UI-Ebene eingrenzen.

---

## Weitere Stolpersteine

| Problem | Erklärung / Lösung |
|---|---|
| `portscan` fehlt | Braucht iptables/Kernel-Rechte; in unprivileged LXC deaktiviert. Für Portscan-Erkennung privilegierten CT oder VM nutzen. |
| SNMP/LLMNR nicht verfügbar | Scapy ist optionale Abhängigkeit: `/opt/opencanary/venv/bin/pip install 'opencanary[required-for-snmp]'` im CT, dann `snmp.enabled`/`llmnr.enabled` auf `true` und Service neu starten. |
| SMB fehlt | Braucht Samba-Installation im CT (`apt-get install samba`) und `smb.enabled: true`; Audit-Log beachten. |
| Version pinnen | `OPENCANARY_VERSION=0.9.10` beim Install/Update setzen; sonst wird die neueste PyPI-Version installiert. |
| Lange Laufzeit beim Install | pip baut ggf. Pakete; 2–5 Minuten sind normal. |
| Viele „Info“-Events nach Start | OpenCanary loggt beim Start Meldungen wie „Added service …“ und „Canary running!!!“ als `logtype 1001`; im Dashboard über den Typ-Filter ausblendbar. |
| HTTP-/Admin-Port verwechselt | Port 80 = Fake-Synology-Köder; Port 8081 = Admin-Web-UI. Beide sind getrennt; Port 80 niemals als Admin-Login nutzen. |

---

## Tests / Live-Nachweis

**Real auf Proxmox VE 9.1.1 getestet (2026-12-24, ProxSmartHome 10.120.1.11, Code-Stand Commit `a34526d`):**

- **Frischer Install** über den veröffentlichten One-Liner (Commit `cc183b0`, `--non-interactive`, ohne `ADMIN_PASSWORD`) → **Exit 0**; Admin-Passwort wurde automatisch generiert (16 Hex-Zeichen) und **in der Erfolgsmeldung** als `Admin-Web-UI: http://10.120.1.138:8081/` + `Admin-Login : Benutzer admin / Passwort …` ausgegeben (seit `a34526d` als hervorgehobener Block ganz am Ende)
- CT **121** `opencanary` @ **`10.120.1.138`** (DHCP), Debian 13, **unprivileged**, `onboot: 1`, Storage `local`, 1 vCPU / 1024 MB / 4 GB
- **Services:** `opencanary` = `active`, `opencanary-admin` = `active`; **13 TCP- und 3 UDP-Köder-Ports** lauschen + Admin-Port **8081** (insgesamt 14 TCP-Listener); Port 22 wird von `twistd` gehalten (kein `sshd`); Prozess läuft als Dienstuser `opencanary`
- **Admin-UI live:** `/health` = 200, Login-Seite erreichbar, `/api/status` ohne Login = 401, Login mit `admin` + generiertem Passwort = 200 und `service: active`; mit dem Passwort aus der Erfolgsmeldung direkt anmeldbar; Logout beendet die Session (danach 401)
- **Live-Events:** HTTP-Köder `GET http://10.120.1.138/` = 200 (Fake-NAS-Login); FTP-, Telnet-, Redis- und HTTP-Ereignisse erzeugt und im Dashboard/API sichtbar; Auto-Refresh im Browser live geprüft (60 → 61 Events nach neuem Köder-Request, ohne Klick)
- **Reboot-Test** (`pct reboot 121`): beide Services wieder `active`, HTTP-Köder 200, `/health` 200, Login 200, alle 13 TCP-/3 UDP-Köder-Ports + 8081 lauschen, IP unverändert `10.120.1.138`, `onboot: 1`
- **Update-Test** (`--update` über denselben veröffentlichten One-Liner, `cc183b0` → `5fc9fa5` → `a34526d`): Exit 0, „Bestehende Admin-Web-UI-Zugangsdaten bleiben erhalten“, Passwort unverändert und weiter gültig, Konfigurations-Hash vorher/nachher identisch (`2a5e5fe77270…`), Admin-UI-Dateien aktualisiert, Service + Verifikation grün; abschließender Block `Admin-Zugang (direkt anmelden):` mit Benutzer und Passwort geprüft
- **Status-Test** (`--status`): Exit 0, zeigt CT/Service/Version/HTTP-Köder/Log-Events sowie `Admin-UI: http://10.120.1.138:8081/ (Service: active)`, `Admin-Status: 200` und `Admin-Login: Benutzer admin / Passwort …`
- **Uninstall-Test** (`--uninstall --yes`, ohne `--id` per Auto-Detect): Exit 0, alter CT 121 inkl. Storage entfernt; danach frischer Install (oben)
- **UI-Check (Playwright, echte Live-Instanz):**
  - Desktop **1440×900**, Tablet **768 px**, weitere Breiten **1024/1280/1920 px**: kein horizontaler Overflow, Tabelle sichtbar, `:focus-visible`/Hover nur auf Hover-Geräten
  - Mobile **320/360/375/390/414/430 px** + **iPhone-13-Emulation** (`is_mobile`, `has_touch`, `device_scale_factor=3`): kein Overflow (`scrollWidth == innerWidth`, `overflow-x: clip`), Karten statt Tabelle ≤ 760 px, Eingaben/Selects/Buttons **16 px**, Touch-Ziele ≥ 44 px
  - Login-Flow: falsches Passwort → Fehlermeldung; richtiges Passwort → Dashboard; Logout → 401; Suche/Typ-Filter/Leerzustand; Screenshots ohne sensible Daten als `docs/preview.png` (1440×900) und `docs/preview-mobile.png` (390×844)
  - **PWA:** Manifest 200 (`application/manifest+json`, `name`, `short_name`, `start_url`, `display: standalone`, `theme_color`, `background_color`, Icons 192/512/maskable), alle Icon-URLs 200 mit korrekten Dimensionen, `apple-touch-icon` 180×180, `sw.js` 200 mit `no-cache`; Service Worker over `localhost` (SSH-Tunnel) = `ready`
  - **Offline (online-only):** über SSH-Tunnel `localhost` → `navigator.serviceWorker.ready` → `context.set_offline(True)` → Reload zeigt klare „Keine Verbindung“-Ansicht mit Retry (keine weiße Seite), keine API-Daten im Cache; online + Retry → Dashboard wieder da; Offline-Banner bei Verbindungsverlust im offenen Dashboard
  - **LAN-HTTP-Hinweis:** Direktzugriff `http://10.120.1.138:8081` ist kein Secure Context → `serviceWorker` nicht verfügbar (erwartet); Manifest/Icons/iOS-Web-Clip funktionieren, vollständige PWA/Offline nur über HTTPS-Reverse-Proxy oder `localhost`-Tunnel
  - Playwright-Bilanz: **66/66** lokal, **66/66** live über SSH-Tunnel, **16/16** live über LAN-URL + iPhone-Emulation
- **Live-Instanz bleibt laufen:** **CT 121 `opencanary` @ `10.120.1.138`**, Admin-Web-UI: `http://10.120.1.138:8081/`, HTTP-Köder: `http://10.120.1.138/`

**Mock-PVE-Harness (lokal, ohne echten Proxmox-Host): 220/220 Tests grün**

```bash
bash harness/run.sh
```

Deckt ab: `bash -n`, `shellcheck -S warning`, innere Heredoc-Skripte, Unit/Config-Prüfung, Admin-Unit/Backend/Static-Dateien, `--help`/Fehlerfälle, Fresh-Install inkl. Admin-Passwort-Generierung und Erfolgsmeldung, Admin-Port/Passwort-Validierung, alle One-Liner-Formen (`--`, `$0`-Fallback, Copy-Paste-Zitat), Storage-Wahl (Thin-Pool mit Reserve, `dir`-Fallback, Voll-Abbruch), Template-Arch-Filter, Static IP, Validierung, Fehlerkette, Idempotenz/Update (Konfigurations- und Admin-Credential-Erhalt), Status inkl. Admin-UI, Uninstall-Schutz, PyPI-Version.

---

## Lizenz

Installer-Repository: MIT (siehe [LICENSE](LICENSE)).  
OpenCanary selbst: BSD-3-Clause, © Thinkst Applied Research – wird per `pip install opencanary` aus PyPI installiert und nicht mitgeliefert.
