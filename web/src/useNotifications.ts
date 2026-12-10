import { useLocation } from "preact-iso";
import { useEffect, useRef } from "preact/hooks";
import { useTidProjection } from "./useTaskStore";
import { taskNeedsAttention } from "./taskProjections";
import { parseTaskId } from "./routing";
import { notificationTaskPath, parseSwMessage } from "./notifications/relay";

export function NotificationEffects({
  activeTaskId,
  signedOut,
  onDismiss,
  startWorkers,
}: {
  activeTaskId: string | null;
  signedOut: boolean;
  onDismiss: (tid: number) => void;
  startWorkers: (path: string, signedOut: boolean) => Promise<void>;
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

  const { path, route } = useLocation();
  useEffect(() => {
    if (!("serviceWorker" in navigator)) return;
    const serviceWorker = navigator.serviceWorker;
    const openTask = (event: MessageEvent<unknown>) => {
      route(notificationTaskPath(parseSwMessage(event.data)));
    };
    serviceWorker.addEventListener("message", openTask);
    return () => {
      serviceWorker.removeEventListener("message", openTask);
    };
  }, [route]);

  useEffect(() => {
    void startWorkers(path, signedOut);
  }, [path, signedOut, startWorkers]);

  return null;
}

export function requestNotificationPermissionFromGesture() {
  if (typeof window === "undefined") return;
  if (!("Notification" in window)) return;
  if (Notification.permission !== "default") return;
  // Optional capability; browsers may reject permission requests by policy.
  void Notification.requestPermission().catch(() => {});
}
