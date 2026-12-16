import {mountShipyardRenderer} from "/renderer.js";

const standaloneMounts = new WeakMap();
const WINDOWS = new Set(["24h", "7d", "30d"]);
// The renderer names an owner action; only this adapter knows where it goes.
const ACTION_PATHS = new Map([["decision", "/api/decision"], ["work/action", "/api/work/action"]]);

export function createStandaloneAdapter(view = window) {
  const controllers = new Set();
  let tornDown = false;

  async function fetchJson(path) {
    if (tornDown) throw new Error("Standalone dashboard adapter is torn down");
    const url = new URL(path, view.location.href);
    if (url.origin !== view.location.origin) throw new Error("Cross-origin dashboard request blocked");
    const controller = new view.AbortController();
    controllers.add(controller);
    try {
      const response = await view.fetch(url.pathname + url.search, {
        headers: {Accept: "application/json"},
        signal: controller.signal,
      });
      if (!response.ok) throw new Error(`Local API returned ${response.status}`);
      return response.json();
    } finally {
      controllers.delete(controller);
    }
  }

  let token = null;

  // Not tied to the abort set: the answer decides whether the Work tab exists,
  // and a write must never be cut off half-way by a remount.
  async function fetchSession() {
    if (tornDown) throw new Error("Standalone dashboard adapter is torn down");
    const response = await view.fetch("/api/session", {headers: {Accept: "application/json"}});
    if (!response.ok) throw new Error(`Local API returned ${response.status}`);
    const session = await response.json();
    token = typeof session?.token === "string" && session.token ? session.token : null;
    return {actions: session?.actions === true, work: session?.work === true, sessions: session?.sessions === true};
  }

  async function postAction(name, body, retried = false) {
    if (tornDown) throw new Error("Standalone dashboard adapter is torn down");
    const path = ACTION_PATHS.get(name);
    if (!path) throw new Error("Unknown dashboard action");
    if (!token) await fetchSession();
    if (!token) throw new Error("Actions are off on this dashboard.");
    const response = await view.fetch(path, {
      method: "POST",
      headers: {Accept: "application/json", "Content-Type": "application/json", "X-Shipyard-Token": token},
      body: JSON.stringify(body),
    });
    let payload = null;
    try { payload = await response.json(); } catch {}
    if (response.ok) return payload;
    // The server issues a new token each time it starts; pick it up once.
    if (response.status === 403 && payload?.error?.code === "missing_token" && !retried) {
      token = null;
      return postAction(name, body, true);
    }
    const error = new Error(payload?.error?.message || `Local API returned ${response.status}`);
    error.status = response.status;
    error.code = payload?.error?.code || null;
    throw error;
  }

  const routeWindow = new URL(view.location.href).searchParams.get("window");
  return {
    initialWindow: WINDOWS.has(routeWindow) ? routeWindow : "7d",
    hostProvenance: null,
    fetchOperator: windowValue => fetchJson(`/api/operator?window=${encodeURIComponent(windowValue)}`),
    fetchEvents: (windowValue, limit) => fetchJson(`/api/events?window=${encodeURIComponent(windowValue)}&limit=${encodeURIComponent(limit)}`),
    fetchSession,
    fetchWork: () => fetchJson("/api/work"),
    fetchSessions: () => fetchJson("/api/sessions"),
    postAction: (name, body) => postAction(name, body),
    subscribe({onOpen, onUpdate, onError}) {
      if (tornDown) throw new Error("Standalone dashboard adapter is torn down");
      const source = new view.EventSource("/api/stream");
      source.addEventListener("open", onOpen);
      source.addEventListener("shipyard", onUpdate);
      source.addEventListener("error", onError);
      return () => {
        source.removeEventListener("open", onOpen);
        source.removeEventListener("shipyard", onUpdate);
        source.removeEventListener("error", onError);
        source.close();
      };
    },
    updateRoute(windowValue) {
      if (!WINDOWS.has(windowValue)) return;
      const url = new URL(view.location.href);
      url.searchParams.set("window", windowValue);
      view.history.pushState({shipyardWindow: windowValue}, "", url);
    },
    subscribeRoute(onWindow) {
      const listener = () => {
        const value = new URL(view.location.href).searchParams.get("window");
        onWindow(WINDOWS.has(value) ? value : "7d");
      };
      view.addEventListener("popstate", listener);
      return () => view.removeEventListener("popstate", listener);
    },
    teardown() {
      tornDown = true;
      for (const controller of controllers) controller.abort();
      controllers.clear();
    },
  };
}

export function bootstrapStandaloneDashboard(root, view = window) {
  standaloneMounts.get(root)?.();
  const adapter = createStandaloneAdapter(view);
  const unmountRenderer = mountShipyardRenderer(root, adapter);
  let mounted = true;
  const teardown = () => {
    if (!mounted) return;
    mounted = false;
    view.removeEventListener("pagehide", teardown);
    unmountRenderer();
    if (standaloneMounts.get(root) === teardown) standaloneMounts.delete(root);
  };
  standaloneMounts.set(root, teardown);
  view.addEventListener("pagehide", teardown, {once: true});
  return teardown;
}

const root = document.getElementById("shipyard-renderer-root");
if (root) bootstrapStandaloneDashboard(root);
