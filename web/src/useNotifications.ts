import { useLocation } from "preact-iso";
import { useEffect, useRef } from "preact/hooks";
import { useTidProjection } from "./useTaskStore";
import { taskNeedsAttention } from "./taskProjections";
import { parseTaskId } from "./routing";

export function NotificationEffects({
  activeTaskId,
  onDismiss,
  startWorkers,
}: {
  activeTaskId: string | null;
  onDismiss: (tid: number) => void;
  startWorkers: (path: string) => Promise<void>;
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

  const { path } = useLocation();
  useEffect(() => {
    void startWorkers(path);
  }, [path, startWorkers]);

  return null;
}

export function requestNotificationPermissionFromGesture() {
  if (typeof window === "undefined") return;
  if (!("Notification" in window)) return;
  if (Notification.permission !== "default") return;
  // Optional capability; browsers may reject permission requests by policy.
  void Notification.requestPermission().catch(() => {});
}
