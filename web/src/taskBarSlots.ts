import type { TaskState } from "./types";

export type BarPane = "task" | "draft";

export function refusal(
  task: Pick<TaskState, "actionRefusals">,
  action: keyof NonNullable<TaskState["actionRefusals"]>,
): string | undefined {
  return task.actionRefusals?.[action] ?? undefined;
}

export function taskBarInputs(task: TaskState) {
  return {
    alive: task.alive,
    virtual: task.resourceKind !== undefined,
    sleeping: task.status === "sleeping",
    ending: task.ending,
    endRequested: task.endRequested,
    paused: task.paused,
    archived: task.archived,
    archiving: task.archiving,
    canKill: task.detailsLoaded && task.canKill,
    hasActionRefusals: task.actionRefusals !== undefined,
    historyLoaded: task.historyLoaded,
    isProcessing: task.isProcessing,
    pauseRefusal: refusal(task, "pause"),
    stopRefusal: refusal(task, "stop"),
    resumeRefusal: refusal(task, "resume"),
    archiveRefusal: refusal(task, "archive"),
    interruptRefusal: refusal(task, "interrupt"),
  };
}

export type TaskBarInputs = ReturnType<typeof taskBarInputs>;

export function pauseSlot(task: TaskBarInputs, pane: BarPane) {
  if (task.paused)
    return {
      kind: "unpause",
      enabled: pane === "task" && task.hasActionRefusals,
    } as const;
  return {
    kind: "pause",
    enabled:
      pane === "task" &&
      task.hasActionRefusals &&
      task.pauseRefusal === undefined,
    reason: task.pauseRefusal,
  } as const;
}

export function endResumeSlot(task: TaskBarInputs, pane: BarPane) {
  if (
    pane === "task" &&
    (task.alive || task.virtual || task.sleeping || task.ending)
  ) {
    return {
      kind: "end",
      enabled: task.hasActionRefusals && task.stopRefusal === undefined,
      reason: task.stopRefusal,
      pressed: task.ending || task.endRequested,
    } as const;
  }
  return {
    kind: "resume",
    enabled:
      pane === "task" &&
      task.historyLoaded &&
      task.hasActionRefusals &&
      task.resumeRefusal === undefined,
    reason: task.resumeRefusal,
  } as const;
}

export function killArchiveSlot(
  task: TaskBarInputs,
  pane: BarPane,
  subtreeKillable: number,
) {
  if (task.canKill || subtreeKillable > 0) return { kind: "kill" } as const;
  return {
    kind: "archive",
    enabled:
      task.hasActionRefusals &&
      task.archiveRefusal === undefined &&
      !task.alive &&
      (pane === "draft" || task.historyLoaded),
    reason: task.archiveRefusal,
  } as const;
}

export function interruptControl(
  task: Pick<
    TaskBarInputs,
    "hasActionRefusals" | "isProcessing" | "interruptRefusal"
  >,
) {
  if (!task.isProcessing) return { shown: false } as const;
  return {
    shown: true,
    enabled: task.hasActionRefusals && task.interruptRefusal === undefined,
    reason: task.interruptRefusal,
  } as const;
}
