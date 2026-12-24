# 🐤 OpenCanary – Proxmox VE One-Liner Installer

Ein-Klick-Installer für [OpenCanary](https://github.com/thinkst/opencanary) (BSD-3-Clause, Thinkst) auf **Proxmox VE** als **Debian-13-LXC** (unprivileged).

OpenCanary ist ein **Multi-Protokoll-Netzwerk-Honeypot** (Low-Interaction): Es startet gefälschte Dienste auf typischen Ports und schreibt jede Interaktion als JSON-Zeile in ein Log – ideal als Frühwarnsystem für Portscans, Login-Versuche und laterale Bewegung im eigenen Netz.

> **Keine Web-UI, kein Dashboard, keine PWA.** OpenCanary ist bewusst ein Headless-Daemon; die kommerzielle Canary-Appliance bringt die Oberfläche mit, die Open-Source-Variante nicht. Verwaltung läuft über `pct enter <CTID>` auf dem Proxmox-Host, Logs über `tail`/`jq`. Ein Dashboard auf dem Honeypot selbst wäre zusätzliche Angriffsfläche und widerspricht dem Köder-Konzept.

---

## One-Liner (auf dem Proxmox-Host als root)

```bash
bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenCanaryServer/main/install/opencanary.sh)"
```

Nicht-interaktiv (Automation):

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
7. Verifiziert: Service aktiv, HTTP-Köder antwortet mit Fake-NAS-Login, **alle 13 TCP- und 3 UDP-Ports** lauschen, HTTP-Request landet als JSON-Event (`logtype 3000`) im Log, Prozess läuft als `opencanary`
8. Gibt Zusammenfassung mit Ports, Log-Kommando, Config-Pfad, Update-/Status-/Entfernen-Befehlen aus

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
# Status (CT, Service, Ports, HTTP-Köder, Log-Events, letztes Event)
CTID=150 bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenCanaryServer/main/install/opencanary.sh)" -- --status

# Update (neueste Version von PyPI; Konfiguration bleibt erhalten)
CTID=150 bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenCanaryServer/main/install/opencanary.sh)" -- --update

# Entfernen (fragt nach; nicht-interaktiv braucht --yes)
CTID=150 bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenCanaryServer/main/install/opencanary.sh)" -- --uninstall

# Konsole / Verwaltung (Port 22 ist der Fake-SSH-Dienst!)
pct enter 150

# Reboot-Test
pct reboot 150
```

Optionen: `--update`, `--status`, `--uninstall`, `--yes`, `--id <VMID>`, `--debug`, `--non-interactive`, `--help`.  
Umgebungsvariablen: `CTID CPU RAM DISK UNPRIV BRIDGE STATIC_IP GATEWAY STORAGE TEMPLATE_STORAGE CT_PASSWORD OPENCANARY_VERSION`.

---

## Sicherheit & Netz

- **Isolieren:** eigenen LXC in separatem VLAN/DMZ betreiben, keine produktiven Dienste/Daten auf demselben Host, keine echten Zugangsdaten im Honeypot hinterlegen.
- **Kein echter SSH-Server:** Port 22 ist absichtlich der SSH-Köder. Administration ausschließlich über `pct enter <CTID>` auf dem Proxmox-Host; es ist keine SSH-Verwaltung im Container eingerichtet.
- **Erkennung, keine Abwehr:** OpenCanary verhindert keine Angriffe, es meldet nur. Es ist kein Ersatz für Firewall/IDS/EDR.
- **Rechte:** Dienst startet als root (Bindung der Ports < 1024) und droppt danach per Twisted `--uid/--gid` auf `opencanary`; Config ist `root:opencanary 640`. Der Installer prüft per `ps`, dass der Prozess als `opencanary` läuft.
- **Netzfreigabe:** Der LXC laucht direkt im LAN (kein Port-Forwarding nötig). Für Zugriff aus dem Internet Ports bewusst und einzeln per Firewall freigeben – ein offener Honeypot zieht Bot-Traffic an (gewollt, aber Logs/Speicher im Blick behalten).
- **Proxmox-Firewall:** Falls aktiviert, Köder-Ports (oder bewusst nur die gewünschten) im CT-Regelwerk freigeben.
- **Backup/Snapshot:** Vor Änderungen an bestehenden CTs/VMs Snapshot/Backup des Proxmox-Hosts erwägen; der Installer fasst fremde CTs/VMs nicht an.

---

## Stolpersteine

| Problem | Erklärung / Lösung |
|---|---|
| „Keine Web-UI/URL“ | OpenCanary ist Headless. Kein Port 8080-Dashboard; Logs per `jq`/SSH-Host oder eigene Auswertung (z. B. HoneyPotServer-Stack mit UI). |
| Port 22 = Fake-SSH | Kein `sshd` im Container; wer per SSH rein will, landet im Köder. Verwaltung nur `pct enter`. Das Proxmox-Debian-13-Template bringt `openssh-server` samt `ssh.socket` auf Port 22 mit – der Installer stoppt, deaktiviert und maskiert `ssh.socket`/`ssh.service`/`sshd-keygen.service` sowie `postfix`, damit alle Köder-Ports frei sind. |
| HTTP `/` liefert 302 | Der `nasLogin`-Skin leitet `/` auf `/index.html` um; `curl -L` oder direkt `/index.html` nutzen. |
| `portscan` fehlt | Braucht iptables/Kernel-Rechte; in unprivileged LXC deaktiviert. Für Portscan-Erkennung privilegierten CT oder VM nutzen. |
| SNMP/LLMNR nicht verfügbar | Scapy optionale Abhängigkeit: `/opt/opencanary/venv/bin/pip install 'opencanary[required-for-snmp]'` im CT, dann `snmp.enabled`/`llmnr.enabled` auf `true` und Service neu starten. |
| SMB fehlt | Braucht Samba-Installation im CT (`apt-get install samba`) und `smb.enabled: true`; Audit-Log beachten. |
| Version pinnen | `OPENCANARY_VERSION=0.9.10` beim Install/Update setzen; sonst wird die neueste PyPI-Version installiert. |
| Lange Laufzeit beim Install | pip baut ggf. Pakete; 2–5 Minuten sind normal. |

---

## Tests / Live-Nachweis

**Real auf Proxmox VE 9.1.1 getestet (2026-12-24, ProxSmartHome 10.120.1.11, Commit `2a552a1`):**

- Frischer Install über den veröffentlichten One-Liner (`raw.githubusercontent.com/HatchetMan111/OpenCanaryServer/main/install/opencanary.sh`) → **Exit 0**
- CT **121** `opencanary` @ **`10.120.1.104:80`**, Debian 13, **unprivileged**, `onboot: 1`, Storage `local`, 1 vCPU / 1024 MB / 4 GB
- `systemctl is-active opencanary` = `active`; HTTP-Köder `GET http://10.120.1.104/` = `200` (Fake-Synology-NAS-Login)
- **13 TCP- und 3 UDP-Köder-Ports** lauschen; Port 22 wird von `twistd` gehalten (kein sshd); `ssh.socket`/`ssh.service` = `masked`, `postfix` = `inactive`
- Prozess läuft nach Portbindung als Dienstuser `opencanary` (Privilegien-Drop per `ps` geprüft)
- Logging: HTTP-Request landet als JSON-Event (`logtype: 3000`) in `/var/log/opencanary/opencanary.log`
- **Reboot-Test** (`pct reboot 121`): Service wieder `active`, HTTP 200, IP unverändert `10.120.1.104`, Port 22 wieder `twistd`, `onboot: 1`
- **Update-Test** (`--update` über denselben veröffentlichten One-Liner): Exit 0, Version 0.9.10 → 0.9.10 (aktuellste PyPI-Version), Konfigurations-Hash vorher/nachher identisch (`2a5e5fe77270…`), Service + HTTP 200 grün
- **Status-Test** (`--status` über denselben One-Liner): Exit 0, CT/Service/Version/HTTP/Log-Events korrekt
- **Uninstall-Test** (`--uninstall --yes`, auch ohne `--id` per Auto-Detect): Exit 0, CT 121 inkl. Storage entfernt
- Erreichbarkeit aus dem LAN (192.168.2.3): `GET http://10.120.1.104/` = `200`
- Keine Web-UI/PWA: OpenCanary ist Headless-Daemon; UI-/Preview-Checks entfallen – Verifikation lief über HTTP-Köder, Ports, Prozess und JSON-Log
- Live-Instanz bleibt laufen: **CT 121 `opencanary` @ `10.120.1.104:80`**

**Mock-PVE-Harness (lokal, ohne echten Proxmox-Host): 160/160 Tests grün**

```bash
bash harness/run.sh
```

Deckt ab: `bash -n`, `shellcheck -S warning`, innere Heredoc-Skripte, Unit/Config-Prüfung, `--help`/Fehlerfälle, Fresh-Install, alle One-Liner-Formen (`--`, `$0`-Fallback, Copy-Paste-Zitat), Storage-Wahl (Thin-Pool mit Reserve, `dir`-Fallback, Voll-Abbruch), Template-Arch-Filter, Static IP, Validierung, Fehlerkette, Idempotenz/Update (Konfigurationserhalt), Status, Uninstall-Schutz, PyPI-Version.

---

## Lizenz

Installer-Repository: MIT (siehe [LICENSE](LICENSE)).  
OpenCanary selbst: BSD-3-Clause, © Thinkst Applied Research – wird per `pip install opencanary` aus PyPI installiert und nicht mitgeliefert.
