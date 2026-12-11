import type {
  TaskListEntry,
  TasksListMessage,
  TaskUpdatedMessage,
} from "./protocol";
import { serverEndpoints } from "./serverEndpoints";
// Browser notification support and sidebar attention tracking.
//
// Attention state is owned by the backend (needsAttention field on tasks).
// The frontend derives the attention set from the attention index.
//
// A SharedWorker maintains its own WebSocket connection and watches for
// needsAttention transitions in tasks_list to create browser Notifications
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
  wsUrl.protocol = wsUrl.protocol === "https:" ? "wss:" : "ws:";
  const iconUrl = new URL("/icon-192.png", origin).href;
  const tid = "tid" satisfies keyof TaskListEntry;
  const needsAttention = "needsAttention" satisfies keyof TaskListEntry;
  const title = "title" satisfies keyof TaskListEntry;
  const notificationBody = "notificationBody" satisfies keyof TaskListEntry;
  const tasks = "tasks" satisfies keyof TasksListMessage;
  const complete = "complete" satisfies keyof TasksListMessage;
  const task = "task" satisfies keyof TaskUpdatedMessage;
  const tasksList = "tasks_list" satisfies TasksListMessage["type"];
  const taskUpdated = "task_updated" satisfies TaskUpdatedMessage["type"];
  return `
var WS_URL = ${JSON.stringify(wsUrl.href)};
var ICON_URL = ${JSON.stringify(iconUrl)};
var state = new Map();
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

function connect() {
  var ws = new WebSocket(WS_URL);
  ws.binaryType = "arraybuffer";
  ws.onopen = function() {
    initialized = false;
    state.clear();
    notifications.forEach(function(n) { try { n.close(); } catch(e) {} });
    notifications.clear();
  };
  ws.onclose = function() { setTimeout(connect, 3000); };
  ws.onerror = function() { ws.close(); };
  ws.onmessage = function(ev) {
    try {
      var text = typeof ev.data === "string" ? ev.data : new TextDecoder().decode(ev.data);
      var raw = JSON.parse(text);
      if (raw.type === "${tasksList}") handleTasksList(raw.${tasks} || [], raw.${complete} === true);
      else if (raw.type === "${taskUpdated}" && raw.${task}) handleTasksList([raw.${task}], false);
    } catch(e) {}
  };
}

function handleTasksList(entries, complete) {
  for (var i = 0; i < entries.length; i++) {
    var e = entries[i];
    var prev = state.get(e.${tid});
    var wasAttention = prev ? prev.needsAttention : false;
    state.set(e.${tid}, { needsAttention: !!e.${needsAttention} });

    if (!initialized) continue;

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
  if (complete) initialized = true;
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
