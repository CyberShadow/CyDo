import type {
  AskUserDraftUpdatedMessage,
  ControlMessage,
  PermissionDraftUpdatedMessage,
} from "./protocol";
import { askUserDraftEquals } from "./promptDrafts";
import type { TaskState } from "./types";

function retainPromptDraft<Draft>(
  previous:
    | { toolUseId: string; draft: Draft; pendingDraftEdit?: string }
    | null
    | undefined,
  toolUseId: string,
  draft: Draft,
) {
  return previous?.toolUseId === toolUseId && previous.pendingDraftEdit
    ? { draft: previous.draft, pendingDraftEdit: previous.pendingDraftEdit }
    : { draft };
}

// A write result, successful or refused, settles its own edit only.
export function settlePromptDraft(
  task: TaskState,
  correlationId: string,
): TaskState {
  const { pendingAskUser, pendingPermission } = task;
  if (pendingAskUser?.pendingDraftEdit === correlationId)
    return {
      ...task,
      pendingAskUser: { ...pendingAskUser, pendingDraftEdit: undefined },
    };
  if (pendingPermission?.pendingDraftEdit === correlationId)
    return {
      ...task,
      pendingPermission: { ...pendingPermission, pendingDraftEdit: undefined },
    };
  return task;
}

export function applyPromptControl(
  task: TaskState,
  message: Extract<
    ControlMessage,
    {
      type:
        | "agent_dialog"
        | "ask_user_question"
        | "permission_prompt"
        | "permission_prompt_timeout_cancelled";
    }
  >,
): TaskState {
  if (message.type === "agent_dialog")
    return { ...task, pendingAgentDialog: message.dialog_id ? message : null };

  const { tool_use_id } = message;
  if (message.type === "permission_prompt_timeout_cancelled") {
    const pending = task.pendingPermission;
    if (pending?.toolUseId !== tool_use_id || pending.expiresAt === undefined)
      return task;
    return {
      ...task,
      pendingPermission: { ...pending, expiresAt: undefined },
    };
  }

  if (tool_use_id === "") throw new Error("Empty prompt tool_use_id");
  if (message.type === "ask_user_question")
    return {
      ...task,
      pendingAskUser:
        tool_use_id !== null
          ? {
              toolUseId: tool_use_id,
              questions: message.questions,
              ...retainPromptDraft(
                task.pendingAskUser,
                tool_use_id,
                message.draft,
              ),
            }
          : null,
    };

  return {
    ...task,
    pendingPermission:
      tool_use_id !== null
        ? {
            toolUseId: tool_use_id,
            toolName: message.name,
            tool_server: message.tool_server,
            input: message.input,
            reason: message.reason,
            expiresAt: message.expires_at,
            ...retainPromptDraft(
              task.pendingPermission,
              tool_use_id,
              message.draft,
            ),
          }
        : null,
  };
}

export function applyPromptDraftUpdate(
  task: TaskState,
  message: AskUserDraftUpdatedMessage | PermissionDraftUpdatedMessage,
): TaskState {
  if (message.type === "permission_draft_updated") {
    const pending = task.pendingPermission;
    if (
      pending?.toolUseId !== message.tool_use_id ||
      pending.pendingDraftEdit ||
      pending.draft.reasonOpen !== message.old_draft.reasonOpen ||
      pending.draft.reason !== message.old_draft.reason
    )
      return task;
    return {
      ...task,
      pendingPermission: { ...pending, draft: message.new_draft },
    };
  }

  const pending = task.pendingAskUser;
  if (
    pending?.toolUseId !== message.tool_use_id ||
    pending.pendingDraftEdit ||
    !askUserDraftEquals(pending.draft, message.old_draft)
  )
    return task;
  return { ...task, pendingAskUser: { ...pending, draft: message.new_draft } };
}
