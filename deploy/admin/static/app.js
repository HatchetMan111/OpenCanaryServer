"use strict";

const state = {
  status: null,
  events: [],
  authenticated: false,
  loading: false,
  refreshTimer: null,
};

const $ = (id) => document.getElementById(id);

const LOGIN_TYPES = new Set([2000, 2001, 3001, 4002, 6001, 7001, 8001, 9001, 9002, 20001]);
const INFO_TYPES = new Set([1000, 1001]);

function el(tag, className, text) {
  const node = document.createElement(tag);
  if (className) node.className = className;
  if (text !== undefined && text !== null) node.textContent = String(text);
  return node;
}

function showView(name) {
  $("login-view").hidden = name !== "login";
  $("app-view").hidden = name !== "app";
  $("offline-view").hidden = name !== "offline";
}

function setOfflineBanner(show) {
  $("offline-banner").hidden = !show;
}

function setAuthed(authed) {
  state.authenticated = authed;
  if (!authed) {
    state.status = null;
    state.events = [];
  }
}

async function api(path, options) {
  let response;
  try {
    response = await fetch(path, {
      credentials: "same-origin",
      cache: "no-store",
      headers: { Accept: "application/json" },
      ...options,
    });
  } catch (err) {
    const netErr = new Error("Netzwerkfehler");
    netErr.network = true;
    throw netErr;
  }
  let data = null;
  try {
    data = await response.json();
  } catch (err) {
    data = null;
  }
  if (!response.ok) {
    const error = new Error((data && data.error) || `HTTP ${response.status}`);
    error.status = response.status;
    throw error;
  }
  return data;
}

function parseTimestamp(raw) {
  if (!raw) return null;
  const s = String(raw).trim();
  const iso = s.includes("T") ? s : s.replace(" ", "T");
  const zoned = /([zZ]|[+-]\d{2}:?\d{2})$/.test(iso) ? iso : `${iso}Z`;
  const d = new Date(zoned);
  return Number.isNaN(d.getTime()) ? null : d;
}

function formatTime(value, utcValue) {
  const d = parseTimestamp(utcValue) || parseTimestamp(value);
  if (!d) return value ? String(value).replace("T", " ").slice(0, 19) : "–";
  return new Intl.DateTimeFormat("de-DE", {
    day: "2-digit",
    month: "2-digit",
    year: "numeric",
    hour: "2-digit",
    minute: "2-digit",
    second: "2-digit",
    hour12: false,
  })
    .format(d)
    .replace(",", "");
}

function sourceText(ev) {
  const host = ev.src_host || "–";
  const port = typeof ev.src_port === "number" && ev.src_port > 0 ? `:${ev.src_port}` : "";
  return `${host}${port}`;
}

function badgeClass(logtype) {
  if (LOGIN_TYPES.has(logtype)) return "badge login";
  if (INFO_TYPES.has(logtype)) return "badge info";
  return "badge";
}

function statCard(label, value, sub) {
  const card = el("div", "stat");
  card.append(el("p", "label", label), el("div", "value", value));
  if (sub) card.append(el("div", "sub", sub));
  return card;
}

function renderStatus() {
  const status = state.status;
  if (!status) return;
  const stats = status.stats || {};
  const services = Array.isArray(status.services) ? status.services : [];
  const disabled = Array.isArray(status.disabled) ? status.disabled : [];
  const inactive = status.service !== "active";

  const pill = $("service-pill");
  pill.textContent = inactive ? "Dienst inaktiv" : "Dienst aktiv";
  pill.className = `pill ${inactive ? "inactive" : "active"}`;

  const statsEl = $("stats");
  statsEl.replaceChildren();
  statsEl.append(
    statCard("Events gesamt", (stats.total ?? 0).toLocaleString("de-DE"), "im OpenCanary-Log"),
    statCard("Letzte 24 h", (stats.events_24h ?? 0).toLocaleString("de-DE"), "Ereignisse"),
    statCard("Quellen 24 h", (stats.sources_24h ?? 0).toLocaleString("de-DE"), "eindeutige IPs"),
    statCard("Dienst", inactive ? "Inaktiv" : "Aktiv", status.hostname || ""),
    statCard("Köder-Dienste", services.length, `${disabled.length} deaktiviert`)
  );

  const chipsEl = $("services");
  chipsEl.replaceChildren();
  for (const svc of services) {
    const chip = el("span", "chip");
    chip.append(el("b", "", svc.name));
    const port = svc.port ? `${svc.port}/${svc.proto || "tcp"}` : svc.proto || "";
    chip.append(el("span", "", port));
    if (svc.banner) chip.title = String(svc.banner);
    chipsEl.append(chip);
  }
  if (!services.length) chipsEl.append(el("span", "muted small", "Keine Köder-Dienste aktiv."));

  $("ports-summary").textContent = `${services.length} aktiv · ${disabled.length} deaktiviert`;
  $("disabled-services").textContent = disabled.length
    ? `Deaktiviert: ${disabled.join(", ")}`
    : "";

  $("updated-at").textContent = status.generated_at
    ? `Stand: ${status.generated_at}`
    : "Stand: unbekannt";
  $("foot-info").textContent =
    `OpenCanary ${status.version || "?"} · Host ${status.hostname || "?"}` +
    (status.node_id ? ` · Node ${status.node_id}` : "");
}

function updateTypeFilter() {
  const select = $("type-filter");
  const current = select.value;
  const labels = [...new Set(state.events.map((ev) => ev.label))].sort((a, b) =>
    a.localeCompare(b, "de")
  );
  select.replaceChildren();
  const all = el("option", "", "Alle Typen");
  all.value = "";
  select.append(all);
  for (const label of labels) {
    const option = el("option", "", label);
    option.value = label;
    select.append(option);
  }
  if (current && labels.includes(current)) select.value = current;
}

function filteredEvents() {
  const query = $("search").value.trim().toLowerCase();
  const type = $("type-filter").value;
  return state.events.filter((ev) => {
    if (type && ev.label !== type) return false;
    if (!query) return true;
    const haystack = [
      ev.label,
      ev.src_host,
      ev.src_port,
      ev.dst_port,
      ev.summary,
      ev.logtype,
    ]
      .join(" ")
      .toLowerCase();
    return haystack.includes(query);
  });
}

function renderEvents() {
  updateTypeFilter();
  const events = filteredEvents();
  const tbody = $("events-body");
  const cards = $("events-cards");
  tbody.replaceChildren();
  cards.replaceChildren();

  for (const ev of events) {
    const tr = el("tr");
    tr.append(el("td", "time", formatTime(ev.time, ev.utc_time)));
    const tdType = el("td");
    tdType.append(el("span", badgeClass(ev.logtype), ev.label));
    tr.append(tdType);
    tr.append(el("td", "src", sourceText(ev)));
    tr.append(el("td", "port", ev.dst_port && ev.dst_port > 0 ? String(ev.dst_port) : "–"));
    const tdSummary = el("td", "summary", ev.summary || "–");
    tdSummary.title = ev.summary || "";
    tr.append(tdSummary);
    tbody.append(tr);

    const card = el("article", "event-card");
    const row = el("div", "row");
    row.append(el("span", badgeClass(ev.logtype), ev.label));
    row.append(el("span", "time", formatTime(ev.time, ev.utc_time)));
    card.append(row);
    card.append(
      el("div", "src", `${sourceText(ev)} → Ziel-Port ${ev.dst_port && ev.dst_port > 0 ? ev.dst_port : "–"}`)
    );
    card.append(el("div", "summary", ev.summary || "–"));
    cards.append(card);
  }

  const total = (state.status && state.status.stats && state.status.stats.total) || state.events.length;
  $("events-meta").textContent = `${events.length} von ${state.events.length} Ereignissen · gesamt ${total}`;

  const empty = events.length === 0;
  $("empty-state").hidden = !empty;
  $("empty-state").textContent = state.events.length
    ? "Keine Ereignisse für den aktuellen Filter."
    : "Noch keine Ereignisse im Log.";
  tbody.closest(".table-wrap").hidden = empty;
  cards.hidden = empty;
}

function renderAll() {
  renderStatus();
  renderEvents();
}

async function loadAll(options = {}) {
  if (state.loading) return;
  state.loading = true;
  try {
    const [status, eventData] = await Promise.all([
      api("/api/status"),
      api("/api/events?limit=200"),
    ]);
    setAuthed(true);
    state.status = status;
    state.events = Array.isArray(eventData.events) ? eventData.events : [];
    setOfflineBanner(false);
    showView("app");
    renderAll();
  } catch (err) {
    if (err.status === 401) {
      setAuthed(false);
      showView("login");
      $("password").focus();
    } else if (options.silent && state.authenticated) {
      setOfflineBanner(true);
    } else {
      showView("offline");
    }
  } finally {
    state.loading = false;
  }
}

async function handleLogin(event) {
  event.preventDefault();
  const username = $("username").value.trim();
  const password = $("password").value;
  const errorEl = $("login-error");
  errorEl.hidden = true;
  if (!username || !password) {
    errorEl.textContent = "Bitte Benutzername und Passwort eingeben.";
    errorEl.hidden = false;
    return;
  }
  const button = $("login-submit");
  button.disabled = true;
  try {
    await api("/api/login", {
      method: "POST",
      headers: { "Content-Type": "application/json", Accept: "application/json" },
      body: JSON.stringify({ username, password }),
    });
    $("password").value = "";
    setAuthed(true);
    await loadAll();
  } catch (err) {
    errorEl.textContent =
      err.network
        ? "Server nicht erreichbar. Bitte Verbindung prüfen."
        : "Benutzername oder Passwort falsch.";
    errorEl.hidden = false;
    $("password").select();
  } finally {
    button.disabled = false;
  }
}

async function handleLogout() {
  try {
    await api("/api/logout", {
      method: "POST",
      headers: { "Content-Type": "application/json", Accept: "application/json" },
      body: "{}",
    });
  } catch (err) {
    // egal – lokal abmelden
  }
  setAuthed(false);
  setOfflineBanner(false);
  showView("login");
  $("password").value = "";
  $("username").focus();
}

function setupAutoRefresh() {
  const saved = localStorage.getItem("oc_admin_autorefresh");
  if (saved === "0") $("autorefresh").checked = false;
  $("autorefresh").addEventListener("change", () => {
    localStorage.setItem("oc_admin_autorefresh", $("autorefresh").checked ? "1" : "0");
  });
  if (state.refreshTimer) clearInterval(state.refreshTimer);
  state.refreshTimer = setInterval(() => {
    if (state.authenticated && $("autorefresh").checked && !document.hidden && !state.loading) {
      loadAll({ silent: true });
    }
  }, 5000);
}

function registerServiceWorker() {
  const secure =
    location.protocol === "https:" ||
    location.hostname === "localhost" ||
    location.hostname === "127.0.0.1";
  if ("serviceWorker" in navigator && secure) {
    window.addEventListener("load", () => {
      navigator.serviceWorker.register("/sw.js").catch(() => {});
    });
  }
}

function init() {
  $("login-form").addEventListener("submit", handleLogin);
  $("logout-btn").addEventListener("click", handleLogout);
  $("refresh-btn").addEventListener("click", () => loadAll({ silent: true }));
  $("offline-retry").addEventListener("click", () => {
    showView("login");
    loadAll();
  });
  $("search").addEventListener("input", renderEvents);
  $("type-filter").addEventListener("change", renderEvents);
  window.addEventListener("online", () => {
    setOfflineBanner(false);
    if (state.authenticated) loadAll({ silent: true });
  });
  window.addEventListener("offline", () => {
    if (state.authenticated) setOfflineBanner(true);
  });
  setupAutoRefresh();
  registerServiceWorker();
  loadAll();
}

document.addEventListener("DOMContentLoaded", init);
