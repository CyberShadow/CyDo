import type {
  AskUserDraftUpdatedMessage,
  AskUserQuestionControlMessage,
  PermissionPromptControlMessage,
} from "./protocol";
import { askUserDraftEquals } from "./promptDrafts";
import type { TaskState } from "./types";

export function applyPromptControl(
  task: TaskState,
  message: AskUserQuestionControlMessage | PermissionPromptControlMessage,
): TaskState {
  const { tool_use_id } = message;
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
        }
      : null,
  };
}

export function applyPromptDraftUpdate(
  task: TaskState,
  message: AskUserDraftUpdatedMessage,
): TaskState {
  const pending = task.pendingAskUser;
  if (
    pending?.toolUseId !== message.tool_use_id ||
    !askUserDraftEquals(pending.draft, message.old_draft)
  )
    return task;
  return { ...task, pendingAskUser: { ...pending, draft: message.new_draft } };
}
