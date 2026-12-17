export function computeStatusClass(t: {
  isProcessing: boolean;
  alive: boolean;
  paused?: boolean;
  ending?: boolean;
  endRequested?: boolean;
  resumable: boolean;
  status?: string;
  hasMessages?: boolean;
  startingDraft?: boolean;
}): string {
  if (t.paused) return "paused";
  if (t.status === "sleeping") return "sleeping";
  if (t.alive && t.endRequested) return "ending";
  if (t.startingDraft) return "starting";
  if (t.isProcessing) return t.status === "waiting" ? "waiting" : "processing";
  if (t.alive && t.ending) return "ending";
  // Between turns but not idle: its background work or sub-tasks will
  // start the next turn.
  if (t.alive) return t.status === "waiting" ? "waiting" : "alive";
  if (t.status === "failed") return "failed";
  if (t.resumable) return "resumable";
  if (t.status === "importable") return "importable";
  if (t.status === "completed") return "completed";
  if (t.status === "pending" && !t.hasMessages) return "draft";
  return "";
}

export function isTaskWaiting(
  task: Parameters<typeof computeStatusClass>[0] | undefined,
): boolean {
  return task !== undefined && computeStatusClass(task) === "waiting";
}

export function canKillTask({ canKill }: { canKill?: boolean }): boolean {
  return canKill === true;
}

export function canResumeTask({
  alive,
  resumable,
}: {
  alive: boolean;
  resumable?: boolean;
}): boolean {
  return !alive && resumable === true;
}
