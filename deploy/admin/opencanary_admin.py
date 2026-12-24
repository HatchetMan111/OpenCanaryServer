#!/usr/bin/env python3
"""OpenCanary Admin Web UI – schlanker Verwaltungs- und Log-Viewer.

Nur Standardbibliothek (Python 3.10+), damit im Honeypot-Container keine
zusätzlichen Abhängigkeiten nötig sind. Läuft als Systemuser `opencanary`
(Systemd-Unit opencanary-admin.service) auf Port 8081.

Sicherheit:
- Login mit Benutzer/Passwort aus /etc/opencanaryd/admin.env (root:opencanary 640)
- Session-Cookie (HttpOnly, SameSite=Lax, 12 h) für die Web-UI; Basic Auth als
  Fallback für curl/Automation (z. B. Installer-Verifikation)
- API liefert nur lesende Daten (Status + Log-Events); keine Schreibaktionen außer Login/Logout
- Keine Secrets im Frontend, keine Cache-Ablage von API-Antworten im Service Worker
"""
from __future__ import annotations

import argparse
import base64
import hmac
import json
import mimetypes
import os
import secrets
import signal
import socket
import sys
import threading
import time
from datetime import datetime, timedelta, timezone
from http import HTTPStatus
from http.cookies import SimpleCookie
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlparse

SESSION_COOKIE = "oc_admin_session"
SESSION_TTL = 12 * 3600
MAX_BODY = 8192
DEFAULT_EVENTS = 100
MAX_EVENTS = 500

LOGTYPE_LABELS = {
    1000: "Boot",
    1001: "Info",
    1002: "Debug",
    1003: "Fehler",
    2000: "FTP Login",
    2001: "FTP Auth",
    3000: "HTTP GET",
    3001: "HTTP Login",
    3002: "HTTP Methode",
    3003: "HTTP Redirect",
    4000: "SSH Verbindung",
    4001: "SSH Version",
    4002: "SSH Login",
    5000: "SMB Datei",
    5001: "Portscan SYN",
    5002: "Portscan OS",
    5003: "Portscan NULL",
    5004: "Portscan XMAS",
    5005: "Portscan FIN",
    6001: "Telnet Login",
    6002: "Telnet Verbindung",
    7001: "Proxy Login",
    8001: "MySQL Login",
    9001: "MSSQL SQL-Auth",
    9002: "MSSQL Win-Auth",
    9003: "MySQL Verbindung",
    10001: "TFTP",
    11001: "NTP monlist",
    12001: "VNC",
    13001: "SNMP",
    14001: "RDP",
    15001: "SIP",
    16001: "Git Clone",
    17001: "Redis Befehl",
    18001: "TCP-Banner",
    18002: "TCP-Banner Keepalive",
    18003: "TCP-Banner Secret",
    18005: "TCP-Banner Daten",
    19001: "LLMNR",
    20001: "MongoDB Login",
}

MODULES = [
    ("ftp", "FTP", "tcp"),
    ("ssh", "SSH", "tcp"),
    ("telnet", "Telnet", "tcp"),
    ("tftp", "TFTP", "udp"),
    ("http", "HTTP", "tcp"),
    ("https", "HTTPS", "tcp"),
    ("httpproxy", "HTTP-Proxy", "tcp"),
    ("git", "Git", "tcp"),
    ("mysql", "MySQL", "tcp"),
    ("mssql", "MSSQL", "tcp"),
    ("redis", "Redis", "tcp"),
    ("rdp", "RDP", "tcp"),
    ("vnc", "VNC", "tcp"),
    ("mongodb", "MongoDB", "tcp"),
    ("sip", "SIP", "udp"),
    ("ntp", "NTP", "udp"),
    ("smb", "SMB", "tcp"),
    ("portscan", "Portscan", "-"),
    ("snmp", "SNMP", "udp"),
    ("llmnr", "LLMNR", "udp"),
    ("tcpbanner", "TCP-Banner", "tcp"),
]

DEFAULT_PORTS = {
    "ftp": 21,
    "ssh": 22,
    "telnet": 23,
    "tftp": 69,
    "http": 80,
    "https": 443,
    "httpproxy": 8080,
    "git": 9418,
    "mysql": 3306,
    "mssql": 1433,
    "redis": 6379,
    "rdp": 3389,
    "vnc": 5900,
    "mongodb": 27017,
    "sip": 5060,
    "ntp": 123,
    "snmp": 161,
    "llmnr": 5355,
    "tcpbanner": 8001,
}

# Konfiguration / Zustand (in main gesetzt)
STATIC_DIR = Path("/opt/opencanary/admin/static")
CONFIG_PATH = Path("/etc/opencanaryd/opencanary.conf")
LOG_PATH = Path("/var/log/opencanary/opencanary.log")
VERSION_FILE = Path("/opt/opencanary/VERSION")
ADMIN_USER = "admin"
ADMIN_PASSWORD = ""

_sessions: dict[str, float] = {}
_sessions_lock = threading.Lock()
_log_lock = threading.Lock()
_log_cache: dict = {"key": None, "events": [], "stats": {}}


# ── Helfer ───────────────────────────────────────────────────────────────────
def load_env_file(path: Path) -> dict[str, str]:
    env: dict[str, str] = {}
    try:
        for line in path.read_text(encoding="utf-8").splitlines():
            line = line.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            key, value = line.split("=", 1)
            env[key.strip()] = value.strip().strip("\"'")
    except OSError as exc:
        print(f"Admin-Env-Datei nicht lesbar ({path}): {exc}", file=sys.stderr)
    return env


def load_config() -> dict:
    try:
        data = json.loads(CONFIG_PATH.read_text(encoding="utf-8"))
        return data if isinstance(data, dict) else {}
    except (OSError, ValueError):
        return {}


def read_version() -> str:
    try:
        return VERSION_FILE.read_text(encoding="utf-8").strip()
    except OSError:
        return "unbekannt"


def parse_utc(raw: object) -> datetime | None:
    if not isinstance(raw, str):
        return None
    try:
        return datetime.strptime(raw[:26], "%Y-%m-%d %H:%M:%S.%f").replace(
            tzinfo=timezone.utc
        )
    except ValueError:
        return None


def summarize_logdata(logdata: object) -> str:
    if not isinstance(logdata, dict):
        return str(logdata)[:800]
    if "msg" in logdata:
        msg = logdata["msg"]
        while isinstance(msg, dict) and "logdata" in msg:
            msg = msg["logdata"]
        return str(msg)[:800]
    if "PATH" in logdata:
        parts = [str(logdata.get("PATH", ""))]
        if logdata.get("USERNAME"):
            parts.append(f"User: {logdata['USERNAME']}")
        if logdata.get("HOSTNAME"):
            parts.append(f"Host: {logdata['HOSTNAME']}")
        if logdata.get("USERAGENT"):
            parts.append(f"UA: {logdata['USERAGENT']}")
        return " · ".join(parts)[:800]
    if "USERNAME" in logdata:
        parts = [f"User: {logdata['USERNAME']}"]
        if "PASSWORD" in logdata:
            parts.append(f"Passwort: {logdata['PASSWORD']}")
        return " · ".join(parts)[:800]
    if "COMMAND" in logdata or "CMD" in logdata:
        cmd = str(logdata.get("COMMAND") or logdata.get("CMD") or "").strip()
        args = str(logdata.get("ARGS") or "").strip()
        if cmd:
            return f"{cmd} {args}".strip()[:800]
        if logdata.get("ERROR"):
            return f"Fehler: {logdata['ERROR']}"[:800]
        return ""
    if "HEADERS" in logdata:
        return json.dumps(logdata["HEADERS"], ensure_ascii=False)[:800]
    parts = []
    for key, value in logdata.items():
        if isinstance(value, (dict, list)):
            value = json.dumps(value, ensure_ascii=False, separators=(",", ":"))
        parts.append(f"{key}={value}")
    return " ".join(parts)[:800]


def normalize_event(data: dict) -> dict:
    logtype_raw = data.get("logtype", 0)
    try:
        logtype = int(logtype_raw)
    except (TypeError, ValueError):
        logtype = 0
    logdata = data.get("logdata")
    return {
        "time": data.get("local_time_adjusted")
        or data.get("local_time")
        or data.get("utc_time")
        or "",
        "utc_time": data.get("utc_time") or "",
        "logtype": logtype,
        "label": LOGTYPE_LABELS.get(logtype, f"Event {logtype}"),
        "src_host": data.get("src_host") or "",
        "src_port": data.get("src_port"),
        "dst_host": data.get("dst_host") or "",
        "dst_port": data.get("dst_port"),
        "node_id": data.get("node_id") or "",
        "summary": summarize_logdata(logdata),
        "logdata": logdata if isinstance(logdata, dict) else {"value": logdata},
    }


def read_events(limit: int) -> tuple[list[dict], dict]:
    """Liest JSONL-Log (gecacht bis mtime/größe sich ändern)."""
    global _log_cache
    try:
        st = os.stat(LOG_PATH)
        key = (st.st_mtime_ns, st.st_size)
    except OSError:
        return [], {"total": 0, "events_24h": 0, "sources_24h": 0, "last_event": ""}

    with _log_lock:
        if _log_cache["key"] != key:
            events: list[dict] = []
            total = 0
            events_24h = 0
            sources: set[str] = set()
            last_event = ""
            cutoff = datetime.now(timezone.utc) - timedelta(hours=24)
            try:
                with open(LOG_PATH, "r", encoding="utf-8", errors="replace") as fh:
                    for line in fh:
                        line = line.strip()
                        if not line:
                            continue
                        try:
                            raw = json.loads(line)
                        except ValueError:
                            continue
                        if not isinstance(raw, dict):
                            continue
                        total += 1
                        ev = normalize_event(raw)
                        events.append(ev)
                        ts = parse_utc(raw.get("utc_time"))
                        if ts is not None and ts >= cutoff:
                            events_24h += 1
                            if ev["src_host"]:
                                sources.add(ev["src_host"])
                        if ev["time"]:
                            last_event = ev["time"]
            except OSError:
                pass
            stats = {
                "total": total,
                "events_24h": events_24h,
                "sources_24h": len(sources),
                "last_event": last_event,
            }
            _log_cache = {"key": key, "events": events, "stats": stats}
        cache = _log_cache

    limit = max(1, min(MAX_EVENTS, limit))
    return cache["events"][-limit:][::-1], cache["stats"]


def get_services(cfg: dict) -> tuple[list[dict], list[str]]:
    enabled: list[dict] = []
    disabled: list[str] = []
    for key, label, proto in MODULES:
        is_on = bool(cfg.get(f"{key}.enabled", False))
        if not is_on:
            disabled.append(label)
            continue
        port_raw = cfg.get(f"{key}.port", DEFAULT_PORTS.get(key))
        try:
            port = int(port_raw)
        except (TypeError, ValueError):
            port = None
        enabled.append(
            {
                "key": key,
                "name": label,
                "port": port,
                "proto": proto,
                "banner": cfg.get(f"{key}.banner")
                or cfg.get(f"{key}.version")
                or "",
                "fake": True,
            }
        )
    return enabled, disabled


def opencanary_active() -> bool:
    proc = Path("/proc")
    try:
        entries = list(proc.iterdir())
    except OSError:
        return False
    for entry in entries:
        if not entry.name.isdigit():
            continue
        try:
            cmd = (entry / "cmdline").read_bytes()
        except OSError:
            continue
        if b"opencanary.tac" in cmd and b"twistd" in cmd:
            return True
    return False


def check_credentials(user: str, password: str) -> bool:
    return hmac.compare_digest(user.encode(), ADMIN_USER.encode()) and hmac.compare_digest(
        password.encode(), ADMIN_PASSWORD.encode()
    )


def create_session() -> str:
    token = secrets.token_urlsafe(32)
    now = time.time()
    with _sessions_lock:
        for key, expires in list(_sessions.items()):
            if expires <= now:
                _sessions.pop(key, None)
        _sessions[token] = now + SESSION_TTL
    return token


def session_valid(token: str) -> bool:
    if not token:
        return False
    now = time.time()
    with _sessions_lock:
        expires = _sessions.get(token)
        if expires is None:
            return False
        if expires <= now:
            _sessions.pop(token, None)
            return False
        return True


def drop_session(token: str) -> None:
    if not token:
        return
    with _sessions_lock:
        _sessions.pop(token, None)


def get_cookie(handler: BaseHTTPRequestHandler, name: str) -> str:
    raw = handler.headers.get("Cookie", "")
    if not raw:
        return ""
    cookie = SimpleCookie()
    try:
        cookie.load(raw)
    except Exception:
        return ""
    morsel = cookie.get(name)
    return morsel.value if morsel else ""


def basic_auth_ok(handler: BaseHTTPRequestHandler) -> bool:
    header = handler.headers.get("Authorization", "")
    if not header.startswith("Basic "):
        return False
    try:
        decoded = base64.b64decode(header[6:].strip()).decode("utf-8")
        user, password = decoded.split(":", 1)
    except Exception:
        return False
    return check_credentials(user, password)


def is_authenticated(handler: BaseHTTPRequestHandler) -> bool:
    if basic_auth_ok(handler):
        return True
    return session_valid(get_cookie(handler, SESSION_COOKIE))


# ── HTTP-Handler ─────────────────────────────────────────────────────────────
class AdminHandler(BaseHTTPRequestHandler):
    server_version = "OpenCanaryAdmin/1.0"
    sys_version = ""
    protocol_version = "HTTP/1.1"
    _is_head = False

    def log_message(self, fmt: str, *args) -> None:  # noqa: A003
        return

    # Hilfsfunktionen
    def _security_headers(self) -> None:
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("X-Frame-Options", "DENY")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header(
            "Content-Security-Policy",
            "default-src 'self'; img-src 'self' data:; style-src 'self'; "
            "script-src 'self'; connect-src 'self'; manifest-src 'self'; "
            "worker-src 'self'; base-uri 'none'; frame-ancestors 'none'",
        )

    def send_json(self, status: int, payload: object, extra: dict | None = None) -> None:
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self._security_headers()
        if extra:
            for key, value in extra.items():
                self.send_header(key, value)
        self.end_headers()
        if self._is_head:
            return
        try:
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def send_text(self, status: int, text: str) -> None:
        body = text.encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "text/plain; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self._security_headers()
        self.end_headers()
        if self._is_head:
            return
        try:
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def send_static(self, path: Path) -> None:
        try:
            body = path.read_bytes()
        except OSError:
            self.send_text(HTTPStatus.NOT_FOUND, "Nicht gefunden\n")
            return
        mime = mimetypes.guess_type(str(path))[0] or "application/octet-stream"
        if path.suffix == ".webmanifest":
            mime = "application/manifest+json"
        if path.suffix == ".js":
            mime = "application/javascript"
        cache = (
            "public, max-age=3600"
            if path.suffix in {".png", ".svg", ".ico"}
            else "no-cache"
        )
        self.send_response(HTTPStatus.OK)
        self.send_header("Content-Type", f"{mime}; charset=utf-8" if mime.startswith("text/") or mime.endswith("json") or mime == "application/javascript" else mime)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", cache)
        self._security_headers()
        self.end_headers()
        if self._is_head:
            return
        try:
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def _serve_static(self, raw_path: str) -> None:
        rel = raw_path.lstrip("/")
        if raw_path in {"/", "/index.html", "/login"}:
            rel = "index.html"
        elif raw_path == "/favicon.ico":
            rel = "icons/favicon.svg"
        allowed = {
            "index.html",
            "app.js",
            "style.css",
            "manifest.webmanifest",
            "sw.js",
            "icons/favicon.svg",
            "icons/icon-192.png",
            "icons/icon-512.png",
            "icons/icon-512-maskable.png",
            "icons/apple-touch-icon-180.png",
        }
        if rel not in allowed:
            self.send_text(HTTPStatus.NOT_FOUND, "Nicht gefunden\n")
            return
        base = STATIC_DIR.resolve()
        target = (base / rel).resolve()
        if base not in target.parents and target != base:
            self.send_text(HTTPStatus.NOT_FOUND, "Nicht gefunden\n")
            return
        self.send_static(target)

    # HEAD: gleiche Header wie GET (Status, Content-Length, CSP), ohne Body
    def do_HEAD(self) -> None:  # noqa: N802
        self._is_head = True
        try:
            self.do_GET()
        finally:
            self._is_head = False

    # GET
    def do_GET(self) -> None:  # noqa: N802
        try:
            parsed = urlparse(self.path)
            path = parsed.path
            if path == "/health":
                self.send_json(HTTPStatus.OK, {"status": "ok"})
                return
            if path == "/api/status":
                if not is_authenticated(self):
                    self.send_json(HTTPStatus.UNAUTHORIZED, {"error": "unauthorized"})
                    return
                cfg = load_config()
                _, stats = read_events(1)
                services, disabled = get_services(cfg)
                self.send_json(
                    HTTPStatus.OK,
                    {
                        "ok": True,
                        "hostname": socket.gethostname(),
                        "version": read_version(),
                        "node_id": cfg.get("device.node_id", ""),
                        "service": "active" if opencanary_active() else "inactive",
                        "admin_ui": {"port": self.server.server_address[1]},
                        "stats": stats,
                        "services": services,
                        "disabled": disabled,
                        "generated_at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
                    },
                )
                return
            if path == "/api/events":
                if not is_authenticated(self):
                    self.send_json(HTTPStatus.UNAUTHORIZED, {"error": "unauthorized"})
                    return
                query = parse_qs(parsed.query)
                limit_raw = (query.get("limit") or [str(DEFAULT_EVENTS)])[0]
                try:
                    limit = int(limit_raw)
                except ValueError:
                    limit = DEFAULT_EVENTS
                events, stats = read_events(limit)
                self.send_json(
                    HTTPStatus.OK,
                    {
                        "events": events,
                        "total": stats["total"],
                        "stats": stats,
                        "generated_at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
                    },
                )
                return
            if path.startswith("/api/"):
                self.send_json(HTTPStatus.NOT_FOUND, {"error": "not_found"})
                return
            self._serve_static(path)
        except Exception as exc:  # noqa: BLE001
            print(f"Admin-UI GET-Fehler: {exc!r}", file=sys.stderr)
            self.send_text(HTTPStatus.INTERNAL_SERVER_ERROR, "Interner Fehler\n")

    # POST
    def do_POST(self) -> None:  # noqa: N802
        try:
            parsed = urlparse(self.path)
            path = parsed.path
            if path not in {"/api/login", "/api/logout"}:
                self.send_json(HTTPStatus.NOT_FOUND, {"error": "not_found"})
                return
            try:
                length = int(self.headers.get("Content-Length", "0"))
            except ValueError:
                length = 0
            if length < 0 or length > MAX_BODY:
                self.send_json(HTTPStatus.REQUEST_ENTITY_TOO_LARGE, {"error": "too_large"})
                return
            body = self.rfile.read(length) if length else b""
            if path == "/api/logout":
                drop_session(get_cookie(self, SESSION_COOKIE))
                cookie = (
                    f"{SESSION_COOKIE}=; HttpOnly; SameSite=Lax; Path=/; Max-Age=0"
                )
                self.send_json(HTTPStatus.OK, {"ok": True}, {"Set-Cookie": cookie})
                return
            try:
                data = json.loads(body.decode("utf-8")) if body else {}
            except (ValueError, UnicodeDecodeError):
                self.send_json(HTTPStatus.BAD_REQUEST, {"error": "invalid_json"})
                return
            user = str(data.get("username", "")) if isinstance(data, dict) else ""
            password = str(data.get("password", "")) if isinstance(data, dict) else ""
            if not check_credentials(user, password):
                time.sleep(0.4)
                self.send_json(
                    HTTPStatus.UNAUTHORIZED,
                    {"error": "Benutzername oder Passwort falsch."},
                )
                return
            token = create_session()
            cookie = (
                f"{SESSION_COOKIE}={token}; HttpOnly; SameSite=Lax; Path=/; "
                f"Max-Age={SESSION_TTL}"
            )
            if self.headers.get("X-Forwarded-Proto", "").lower() == "https":
                cookie += "; Secure"
            self.send_json(HTTPStatus.OK, {"ok": True}, {"Set-Cookie": cookie})
        except Exception as exc:  # noqa: BLE001
            print(f"Admin-UI POST-Fehler: {exc!r}", file=sys.stderr)
            self.send_text(HTTPStatus.INTERNAL_SERVER_ERROR, "Interner Fehler\n")

    def do_OPTIONS(self) -> None:  # noqa: N802
        self.send_text(HTTPStatus.METHOD_NOT_ALLOWED, "Methode nicht erlaubt\n")

    def do_PUT(self) -> None:  # noqa: N802
        self.send_text(HTTPStatus.METHOD_NOT_ALLOWED, "Methode nicht erlaubt\n")

    def do_DELETE(self) -> None:  # noqa: N802
        self.send_text(HTTPStatus.METHOD_NOT_ALLOWED, "Methode nicht erlaubt\n")


class AdminServer(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True


def main() -> int:
    global STATIC_DIR, CONFIG_PATH, LOG_PATH, VERSION_FILE, ADMIN_USER, ADMIN_PASSWORD

    parser = argparse.ArgumentParser(description="OpenCanary Admin Web UI")
    parser.add_argument("--host", default="0.0.0.0")
    parser.add_argument("--port", type=int, default=8081)
    parser.add_argument("--static", default=str(STATIC_DIR))
    parser.add_argument("--config", default=str(CONFIG_PATH))
    parser.add_argument("--log", default=str(LOG_PATH))
    parser.add_argument("--version-file", default=str(VERSION_FILE))
    parser.add_argument("--env", default="/etc/opencanaryd/admin.env")
    args = parser.parse_args()

    STATIC_DIR = Path(args.static)
    CONFIG_PATH = Path(args.config)
    LOG_PATH = Path(args.log)
    VERSION_FILE = Path(args.version_file)

    env = load_env_file(Path(args.env))
    ADMIN_USER = env.get("ADMIN_USER", "admin") or "admin"
    ADMIN_PASSWORD = env.get("ADMIN_PASSWORD", "")
    if not ADMIN_PASSWORD:
        print(
            f"ADMIN_PASSWORD fehlt in {args.env} – Admin-UI nicht gestartet.",
            file=sys.stderr,
        )
        return 1
    if not STATIC_DIR.is_dir():
        print(f"Static-Verzeichnis fehlt: {STATIC_DIR}", file=sys.stderr)
        return 1

    server = AdminServer((args.host, args.port), AdminHandler)
    server.allow_reuse_address = True

    def _stop(_signum, _frame):
        threading.Thread(target=server.shutdown, daemon=True).start()

    signal.signal(signal.SIGTERM, _stop)
    signal.signal(signal.SIGINT, _stop)
    print(
        f"OpenCanary Admin UI läuft auf http://{args.host}:{args.port} "
        f"(Benutzer: {ADMIN_USER})",
        flush=True,
    )
    try:
        server.serve_forever(poll_interval=0.5)
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
