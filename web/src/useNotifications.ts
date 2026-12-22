import type {
  AttentionSnapshotMessage,
  TaskAttentionMessage,
} from "./protocol";
import { serverEndpoints } from "./serverEndpoints";
import {
  RECONNECT_PROBE_INITIAL_MS,
  RECONNECT_PROBE_MAX_MS,
} from "./reconnectPolicy";
// Browser notification support and sidebar attention tracking.
//
// Attention state is owned by the backend (needsAttention field on tasks).
// The frontend derives the attention set from the attention index.
//
// A SharedWorker maintains its own WebSocket connection and watches for
// needsAttention transitions on the attention feed to create browser Notifications
// reliably even when all tabs are backgrounded/frozen.

import { useEffect, useRef } from "preact/hooks";
import { useTidProjection } from "./useTaskStore";
import { taskNeedsAttention } from "./taskProjections";
import { parseTaskId } from "./routing";

// ---------------------------------------------------------------------------
// SharedWorker — detects needsAttention transitions for browser Notifications
// ---------------------------------------------------------------------------

// Notifications carry CyDo's icon, which identifies them as CyDo's to what
// receives them (e.g. a desktop notification daemon or a monitor of it): the
// title and body are only the task's. It is absolute, as a worker made from a
// blob: URL has no base to resolve a relative one against.
export function makeWorkerCode(origin: string) {
  const wsUrl = new URL(serverEndpoints.ws, origin);
  wsUrl.searchParams.set("feed", "attention");
  wsUrl.protocol = wsUrl.protocol === "https:" ? "wss:" : "ws:";
  const statusUrl = new URL(serverEndpoints.authStatus, origin).href;
  const iconUrl = new URL("/icon-192.png", origin).href;
  const snapshot =
    "attention_snapshot" satisfies AttentionSnapshotMessage["type"];
  const update = "task_attention" satisfies TaskAttentionMessage["type"];
  const tasks = "tasks" satisfies keyof AttentionSnapshotMessage;
  const tid = "tid" satisfies keyof TaskAttentionMessage;
  const needsAttention = "needsAttention" satisfies keyof TaskAttentionMessage;
  const title = "title" satisfies keyof TaskAttentionMessage;
  const notificationBody =
    "notificationBody" satisfies keyof TaskAttentionMessage;
  return `
var WS_URL = ${JSON.stringify(wsUrl.href)};
var STATUS_URL = ${JSON.stringify(statusUrl)};
var PROBE_INITIAL_MS = ${JSON.stringify(RECONNECT_PROBE_INITIAL_MS)};
var PROBE_MAX_MS = ${JSON.stringify(RECONNECT_PROBE_MAX_MS)};
var probeDelay = PROBE_INITIAL_MS;
var ICON_URL = ${JSON.stringify(iconUrl)};
var attention = new Set();
var notifications = new Map();
var ports = [];
var portFocus = [];
var initialized = false;

self.onconnect = function(e) {
  var port = e.ports[0];
  var idx = ports.length;
  ports.push(port);
  portFocus.push(false);
  port.onmessage = function(msg) {
    if (msg.data && msg.data.type === "tab-state") {
      portFocus[idx] = msg.data.hasFocus;
    }
  };
  port.start();
};

function anyTabFocused() {
  for (var i = 0; i < portFocus.length; i++) {
    if (portFocus[i]) return true;
  }
  return false;
}

function scheduleProbe() {
  setTimeout(function() {
    return fetch(STATUS_URL, { cache: "no-store" }).then(function(response) {
      if (response.status === 401) return;
      if (response.ok) connect();
      else scheduleProbe();
    }, scheduleProbe);
  }, probeDelay);
  probeDelay = Math.min(probeDelay * 2, PROBE_MAX_MS);
}

function connect() {
  var ws = new WebSocket(WS_URL);
  ws.binaryType = "arraybuffer";
  ws.onopen = function() {
    initialized = false;
    attention.clear();
    notifications.forEach(function(n) { try { n.close(); } catch(e) {} });
    notifications.clear();
  };
  ws.onclose = scheduleProbe;
  ws.onerror = function() { ws.close(); };
  ws.onmessage = function(ev) {
    try {
      var text = typeof ev.data === "string" ? ev.data : new TextDecoder().decode(ev.data);
      var raw = JSON.parse(text);
      if (raw.type === "${snapshot}") {
        attention = new Set(raw.${tasks}.map(function(task) { return task.tid; }));
        initialized = true;
        probeDelay = PROBE_INITIAL_MS;
      } else if (raw.type === "${update}" && initialized) {
        handleTaskAttention(raw);
      }
    } catch(e) {}
  };
}

function handleTaskAttention(e) {
  var wasAttention = attention.has(e.${tid});
  if (e.${needsAttention}) attention.add(e.${tid});
  else attention.delete(e.${tid});

  if (!wasAttention && e.${needsAttention}) {
    if (!anyTabFocused() && typeof Notification !== "undefined") {
      var title = e.${title} || ("Task " + e.${tid});
      var body = e.${notificationBody} || "Awaiting input";
      var n = new Notification(title, { body: body, tag: "cydo-" + e.${tid}, icon: ICON_URL });
      notifications.set(e.${tid}, n);
    }
  } else if (wasAttention && !e.${needsAttention}) {
    var existing = notifications.get(e.${tid});
    if (existing) {
      try { existing.close(); } catch(ex) {}
      notifications.delete(e.${tid});
    }
  }
}

connect();
`;
}

let worker: SharedWorker | null = null;

function startWorker() {
  if (worker) return;
  try {
    const blob = new Blob([makeWorkerCode(location.origin)], {
      type: "application/javascript",
    });
    const url = URL.createObjectURL(blob);
    worker = new SharedWorker(url, { name: "cydo-notifications" });
    worker.onerror = (e) => {
      console.error("[CyDo] SharedWorker error:", e);
    };
    worker.port.start();
  } catch (e) {
    console.error("[CyDo] Failed to create SharedWorker:", e);
    worker = null;
  }
}

// ---------------------------------------------------------------------------
// Notification effects — auto-dismiss and worker
// ---------------------------------------------------------------------------

export function NotificationEffects({
  activeTaskId,
  onDismiss,
}: {
  activeTaskId: string | null;
  onDismiss: (tid: number) => void;
}) {
  // Auto-dismiss: when viewing a task with attention and tab is focused
  const onDismissRef = useRef(onDismiss);
  onDismissRef.current = onDismiss;

  const tid = parseTaskId(activeTaskId);
  const activeNeedsAttention = useTidProjection(tid, taskNeedsAttention);
  useEffect(() => {
    if (tid === null || !activeNeedsAttention) return;

    const dismiss = () => {
      if (document.hasFocus()) onDismissRef.current(tid);
    };
    dismiss(); // dismiss immediately if focused
    window.addEventListener("focus", dismiss);
    return () => {
      window.removeEventListener("focus", dismiss);
    };
  }, [tid, activeNeedsAttention]);

  // Start SharedWorker and report focus state
  useEffect(() => {
    startWorker();
    const sendFocus = () => {
      worker?.port.postMessage({
        type: "tab-state",
        hasFocus: document.hasFocus(),
      });
    };
    sendFocus();
    window.addEventListener("focus", sendFocus);
    window.addEventListener("blur", sendFocus);
    document.addEventListener("visibilitychange", sendFocus);
    return () => {
      window.removeEventListener("focus", sendFocus);
      window.removeEventListener("blur", sendFocus);
      document.removeEventListener("visibilitychange", sendFocus);
    };
  }, []);

  return null;
}

export function requestNotificationPermissionFromGesture() {
  if (typeof window === "undefined") return;
  if (!("Notification" in window)) return;
  if (Notification.permission !== "default") return;
  // Optional capability; browsers may reject permission requests by policy.
  void Notification.requestPermission().catch(() => {});
}
