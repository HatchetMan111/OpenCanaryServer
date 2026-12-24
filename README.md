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
pct exec <CTID> -- sed -i 's/^ADMIN_PASSWORD=.*/ADMIN_PASSWORD=MeinNeuesPasswort/' /etc/opencanaryd/admin.env
pct exec <CTID> -- systemctl restart opencanary-admin
```

Alternativ `/etc/opencanaryd/admin.env` löschen und `--update` mit `ADMIN_PASSWORD=...` (oder leer für neu generiert) ausführen. **`--update` behält bestehende Zugangsdaten und die OpenCanary-Konfiguration bei.**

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

## Stolpersteine

| Problem | Erklärung / Lösung |
|---|---|
| „Auf Port 80 kommt ein Synology-Login“ | Das ist der **HTTP-Köder** (Fake-NAS, Skin `nasLogin`), nicht die Admin-UI. Die Admin-UI läuft auf **Port 8081** (`http://<CT-IP>:8081/`). |
| Admin-UI nicht erreichbar | `systemctl status opencanary-admin` im CT prüfen (`pct exec <CTID> -- journalctl -u opencanary-admin -n 50`); Port 8081 per Firewall/VLAN freigeben; `--status` zeigt `Admin-UI`/`Admin-Status`. |
| Admin-Passwort vergessen | Steht in `/etc/opencanaryd/admin.env` im CT: `pct exec <CTID> -- cat /etc/opencanaryd/admin.env`. Ändern per `sed` + `systemctl restart opencanary-admin` oder Datei löschen und `--update` (generiert neu). |
| `ADMIN_PORT` ungültig | Muss zwischen 1024 und 65535 liegen und darf nicht mit einem Köder-Port (21, 22, 23, 69, 80, 123, 443, 1433, 3306, 3389, 5060, 5900, 6379, 8080, 9418, 27017) kollidieren. |
| Kein „Installieren“-Button / kein Offline auf dem Handy | `http://<CT-IP>:8081` ist kein Secure Context. Manifest/Icons/iOS-Web-Clip gehen, Service Worker/Offline nur über HTTPS-Reverse-Proxy oder `localhost` (SSH-Tunnel). |
| Port 22 = Fake-SSH | Kein `sshd` im Container; wer per SSH rein will, landet im Köder. Verwaltung nur `pct enter`. Das Proxmox-Debian-13-Template bringt `openssh-server` samt `ssh.socket` auf Port 22 mit – der Installer stoppt, deaktiviert und maskiert `ssh.socket`/`ssh.service`/`sshd-keygen.service` sowie `postfix`, damit alle Köder-Ports frei sind. |
| HTTP `/` liefert 302 | Der `nasLogin`-Skin leitet `/` auf `/index.html` um; `curl -L` oder direkt `/index.html` nutzen. |
| `portscan` fehlt | Braucht iptables/Kernel-Rechte; in unprivileged LXC deaktiviert. Für Portscan-Erkennung privilegierten CT oder VM nutzen. |
| SNMP/LLMNR nicht verfügbar | Scapy optionale Abhängigkeit: `/opt/opencanary/venv/bin/pip install 'opencanary[required-for-snmp]'` im CT, dann `snmp.enabled`/`llmnr.enabled` auf `true` und Service neu starten. |
| SMB fehlt | Braucht Samba-Installation im CT (`apt-get install samba`) und `smb.enabled: true`; Audit-Log beachten. |
| Version pinnen | `OPENCANARY_VERSION=0.9.10` beim Install/Update setzen; sonst wird die neueste PyPI-Version installiert. |
| Lange Laufzeit beim Install | pip baut ggf. Pakete; 2–5 Minuten sind normal. |
| Viele „Info“-Events nach Start | OpenCanary loggt beim Start Meldungen wie „Added service …“ und „Canary running!!!“ als `logtype 1001`; im Dashboard über den Typ-Filter ausblendbar. |

---

## Tests / Live-Nachweis

**Real auf Proxmox VE 9.1.1 getestet (2026-12-24, ProxSmartHome 10.120.1.11, Code-Stand Commit `5fc9fa5`):**

- **Frischer Install** über den veröffentlichten One-Liner (Commit `cc183b0`, `--non-interactive`, ohne `ADMIN_PASSWORD`) → **Exit 0**; Admin-Passwort wurde automatisch generiert (16 Hex-Zeichen) und **in der Erfolgsmeldung** als `Admin-Web-UI: http://10.120.1.138:8081/` + `Admin-Login : Benutzer admin / Passwort …` ausgegeben
- CT **121** `opencanary` @ **`10.120.1.138`** (DHCP), Debian 13, **unprivileged**, `onboot: 1`, Storage `local`, 1 vCPU / 1024 MB / 4 GB
- **Services:** `opencanary` = `active`, `opencanary-admin` = `active`; **13 TCP- und 3 UDP-Köder-Ports** lauschen + Admin-Port **8081** (insgesamt 14 TCP-Listener); Port 22 wird von `twistd` gehalten (kein `sshd`); Prozess läuft als Dienstuser `opencanary`
- **Admin-UI live:** `/health` = 200, Login-Seite erreichbar, `/api/status` ohne Login = 401, Login mit `admin` + generiertem Passwort = 200 und `service: active`; mit dem Passwort aus der Erfolgsmeldung direkt anmeldbar; Logout beendet die Session (danach 401)
- **Live-Events:** HTTP-Köder `GET http://10.120.1.138/` = 200 (Fake-NAS-Login); FTP-, Telnet-, Redis- und HTTP-Ereignisse erzeugt und im Dashboard/API sichtbar; Auto-Refresh im Browser live geprüft (60 → 61 Events nach neuem Köder-Request, ohne Klick)
- **Reboot-Test** (`pct reboot 121`): beide Services wieder `active`, HTTP-Köder 200, `/health` 200, Login 200, alle 13 TCP-/3 UDP-Köder-Ports + 8081 lauschen, IP unverändert `10.120.1.138`, `onboot: 1`
- **Update-Test** (`--update` über denselben veröffentlichten One-Liner, `cc183b0` → `5fc9fa5`): Exit 0, „Bestehende Admin-Web-UI-Zugangsdaten bleiben erhalten“, Passwort unverändert und weiter gültig, Konfigurations-Hash vorher/nachher identisch (`2a5e5fe77270…`), Admin-UI-Dateien aktualisiert, Service + Verifikation grün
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
