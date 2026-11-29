import type { TaskState } from "../types";
import { TaskLink, resourceOwnerTid } from "./TaskLink";
import { useTaskIndex } from "../useTaskStore";
import { lineageLookup } from "../taskProjections";

const resourceLabels = {
  claude_subagent: ["subagent", "Claude"],
  claude_pre_undo: ["pre-undo history", "Claude"],
  codex_thread: ["child thread", "Codex"],
  copilot_subagent: ["subagent", "Copilot"],
} as const;

export function ResourceTaskNotice({
  task,
  missing = false,
}: {
  task: Pick<TaskState, "tid" | "resourceKind" | "parentTid">;
  missing?: boolean;
}) {
  const { byTid } = lineageLookup(useTaskIndex("lineage"));
  if (!task.resourceKind)
    throw new Error("Resource notice requires a virtual task");
  const [name, harness] = resourceLabels[task.resourceKind];
  const owner = resourceOwnerTid(task, (tid) => byTid.get(tid));
  return (
    <div class={missing ? "import-placeholder" : "resume-bar"}>
      {missing ? (
        <span>
          This {name} no longer exists in {harness}.
        </span>
      ) : (
        <span>
          {harness} {name}
          {owner !== undefined ? " of " : ""}
        </span>
      )}
      {owner !== undefined && (
        <TaskLink tid={owner} layout="chip" testId="resource-owner-link" />
      )}
      {!missing && <span>{owner !== undefined ? ", " : " · "}read-only</span>}
    </div>
  );
}
