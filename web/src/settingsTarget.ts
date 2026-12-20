import type { ServerAgenticConfigUi } from "./generated/protocol";
import type { TaskState } from "./types";

export const configureEntryPoint = "configure";

export function settingsTask(task: TaskState) {
  return {
    tid: task.tid,
    uuid: task.uuid,
    workspace: task.workspace,
    agentName: task.agentName,
    entryPoint: task.entryPoint,
    parentTid: task.parentTid,
    archived: task.archived,
    archiving: task.archiving,
    status: task.status,
    createdAt: task.createdAt,
    firstSubmissionAccepted: task.firstSubmissionAccepted,
    outboxLength: task.outbox.length,
    pendingSealCount: task.pendingSeals.length,
  };
}

type SettingsTask = ReturnType<typeof settingsTask>;
type Target = { tid: number; uuid: string; agentName: string | undefined };

export type SettingsTarget =
  | { action: "create" }
  | { action: "use"; target: Target }
  | { action: "set-agent"; target: Target };

export function settingsTarget(
  tasks: Iterable<SettingsTask>,
  config: ServerAgenticConfigUi,
  agent: string,
): SettingsTarget {
  const candidates = Array.from(tasks)
    .filter(
      (task): task is SettingsTask & { tid: number } =>
        task.tid !== null &&
        task.workspace === config.workspace &&
        task.entryPoint === configureEntryPoint &&
        (task.parentTid ?? 0) <= 0 &&
        !task.archived &&
        !task.archiving &&
        !["completed", "failed", "importable"].includes(task.status),
    )
    .sort((a, b) => (b.createdAt ?? 0) - (a.createdAt ?? 0) || b.tid - a.tid);
  const unsent = (task: SettingsTask) =>
    task.status === "pending" &&
    !task.firstSubmissionAccepted &&
    task.outboxLength === 0 &&
    task.pendingSealCount === 0;
  const started = candidates.find(
    (task) => task.agentName === agent && !unsent(task),
  );
  if (started) return { action: "use", target: started };

  const drafts = candidates.filter(unsent);
  const draft = drafts.find((task) => task.agentName === agent);
  if (draft) return { action: "use", target: draft };
  const reusable = drafts[0];
  return reusable
    ? { action: "set-agent", target: reusable }
    : { action: "create" };
}
