import type { interruptControl } from "../taskBarSlots";
import type { TaskState } from "../types";
import { TaskLink, resourceOwnerTid } from "./TaskLink";
import { useTaskIndex } from "../useTaskStore";
import { admits, lineageLookup } from "../taskProjections";

const resourceLabels = {
  claude_subagent: ["subagent", "Claude"],
  claude_pre_undo: ["pre-undo history", "Claude"],
  codex_thread: ["child thread", "Codex"],
  copilot_subagent: ["subagent", "Copilot"],
  agy_subagent: ["subagent", "Antigravity"],
  opencode_session: ["subagent", "OpenCode"],
} as const;

export function ResourceTaskNotice({
  task,
  missing = false,
  onInterrupt,
  interrupt = { shown: false },
  disabled,
}: {
  task: Pick<
    TaskState,
    "tid" | "resourceKind" | "parentTid" | "actionRefusals"
  >;
  missing?: boolean;
  onInterrupt?: () => void;
  interrupt?: ReturnType<typeof interruptControl>;
  disabled?: boolean;
}) {
  const { byTid } = lineageLookup(useTaskIndex("lineage"));
  if (!task.resourceKind)
    throw new Error("Resource notice requires a virtual task");
  const [name, harness] = resourceLabels[task.resourceKind];
  const owner = resourceOwnerTid(task, (tid) => byTid.get(tid));
  return (
    <div class={missing ? "import-placeholder" : "resume-bar"}>
      {missing ? (
        <>
          <span>
            This {name} no longer exists in {harness}.
          </span>
          {owner !== undefined && (
            <TaskLink tid={owner} layout="chip" testId="resource-owner-link" />
          )}
        </>
      ) : (
        <span class="resource-task-notice-text">
          {harness} {name}
          {owner !== undefined && (
            <>
              {" of "}
              <TaskLink
                tid={owner}
                layout="chip"
                testId="resource-owner-link"
              />
            </>
          )}
          {!admits(task, "send") && !admits(task, "draft") && (
            <>{owner !== undefined ? ", " : " · "}read-only</>
          )}
        </span>
      )}
      {interrupt.shown && (
        <button
          class="btn btn-stop"
          onClick={onInterrupt}
          disabled={disabled || !interrupt.enabled}
          title={interrupt.reason}
        >
          Interrupt
        </button>
      )}
    </div>
  );
}
