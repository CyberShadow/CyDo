import type {
  AskUserDraftUpdatedMessage,
  AskUserQuestionControlMessage,
  PermissionPromptControlMessage,
  PermissionDraftUpdatedMessage,
  PermissionPromptTimeoutCancelledMessage,
} from "./protocol";
import { askUserDraftEquals } from "./promptDrafts";
import type { TaskState } from "./types";

export function applyPromptControl(
  task: TaskState,
  message:
    | AskUserQuestionControlMessage
    | PermissionPromptControlMessage
    | PermissionPromptTimeoutCancelledMessage,
): TaskState {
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

  // Empty IDs clear resolved prompts.
  if (message.type === "ask_user_question")
    return {
      ...task,
      pendingAskUser: tool_use_id
        ? {
            toolUseId: tool_use_id,
            questions: message.questions,
            draft: message.draft,
          }
        : null,
    };

  return {
    ...task,
    pendingPermission: tool_use_id
      ? {
          toolUseId: tool_use_id,
          toolName: message.name,
          tool_server: message.tool_server,
          input: message.input,
          reason: message.reason,
          expiresAt: message.expires_at,
          draft: message.draft,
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
    !askUserDraftEquals(pending.draft, message.old_draft)
  )
    return task;
  return { ...task, pendingAskUser: { ...pending, draft: message.new_draft } };
}
