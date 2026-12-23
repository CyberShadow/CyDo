import type {
  AskUserDraftUpdatedMessage,
  AskUserQuestionDraft,
  ControlMessage,
  PermissionDraftUpdatedMessage,
  PermissionPromptDraft,
} from "./protocol";
import { askUserDraftEquals, permissionDraftEquals } from "./promptDrafts";
import type { TaskState } from "./types";

type PromptEdit<Draft> = { toolUseId: string; draft: Draft };
type LivePrompt<Draft> = PromptEdit<Draft> & { pendingDraftEdit?: string };

export type InterruptedPromptEdits = {
  pendingAskUser?: PromptEdit<AskUserQuestionDraft>;
  pendingPermission?: PromptEdit<PermissionPromptDraft>;
};

type PromptField = keyof InterruptedPromptEdits;

export type PromptDraftWrite = {
  [Field in PromptField]: NonNullable<InterruptedPromptEdits[Field]> & {
    field: Field;
    correlation: string;
  };
}[PromptField];

function interruptPromptEdit<Draft>(
  prompt: LivePrompt<Draft> | null | undefined,
  previous: PromptEdit<Draft> | undefined,
): PromptEdit<Draft> | undefined {
  if (prompt === undefined) return previous;
  if (prompt?.pendingDraftEdit)
    return { toolUseId: prompt.toolUseId, draft: prompt.draft };
}

export function interruptPromptEdits(
  task: TaskState,
  previous: InterruptedPromptEdits | undefined,
): InterruptedPromptEdits | undefined {
  const pendingAskUser = interruptPromptEdit(
    task.pendingAskUser,
    previous?.pendingAskUser,
  );
  const pendingPermission = interruptPromptEdit(
    task.pendingPermission,
    previous?.pendingPermission,
  );
  if (pendingAskUser || pendingPermission)
    return { pendingAskUser, pendingPermission };
}

function recoverPromptEdit<Draft, Prompt extends LivePrompt<Draft>>(
  prompt: Prompt | null | undefined,
  edit: PromptEdit<Draft>,
  equals: (a: Draft, b: Draft) => boolean,
  newCorrelation: () => string,
) {
  if (prompt?.pendingDraftEdit !== undefined)
    throw new Error("Cannot recover an interrupted edit over a live edit");
  if (prompt?.toolUseId !== edit.toolUseId || equals(prompt.draft, edit.draft))
    return;
  const correlation = newCorrelation();
  return {
    prompt: { ...prompt, draft: edit.draft, pendingDraftEdit: correlation },
    correlation,
  };
}

export function recoverPromptEdits(
  task: TaskState,
  interrupted: InterruptedPromptEdits,
  fields: readonly PromptField[],
  newCorrelation: () => string,
) {
  const remaining = { ...interrupted };
  const writes: PromptDraftWrite[] = [];

  if (fields.includes("pendingAskUser") && interrupted.pendingAskUser) {
    const edit = interrupted.pendingAskUser;
    delete remaining.pendingAskUser;
    const recovered = recoverPromptEdit(
      task.pendingAskUser,
      edit,
      askUserDraftEquals,
      newCorrelation,
    );
    if (recovered) {
      task = { ...task, pendingAskUser: recovered.prompt };
      writes.push({
        field: "pendingAskUser",
        ...edit,
        correlation: recovered.correlation,
      });
    }
  }
  if (fields.includes("pendingPermission") && interrupted.pendingPermission) {
    const edit = interrupted.pendingPermission;
    delete remaining.pendingPermission;
    const recovered = recoverPromptEdit(
      task.pendingPermission,
      edit,
      permissionDraftEquals,
      newCorrelation,
    );
    if (recovered) {
      task = { ...task, pendingPermission: recovered.prompt };
      writes.push({
        field: "pendingPermission",
        ...edit,
        correlation: recovered.correlation,
      });
    }
  }

  return {
    task,
    remaining:
      remaining.pendingAskUser || remaining.pendingPermission
        ? remaining
        : undefined,
    writes,
  };
}

function retainPromptDraft<Draft>(
  previous: LivePrompt<Draft> | null | undefined,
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
  if (message.type === "agent_dialog") {
    const shown = task.pendingAgentDialog;
    // A countdown starting or stopping re-sends the dialog, which leaves a
    // sent answer pending.
    const counting =
      shown?.dialog_id === message.dialog_id &&
      shown.deadline_ms !== message.deadline_ms;
    const next =
      counting && shown.sending
        ? { ...message, sending: shown.sending }
        : message;
    return { ...task, pendingAgentDialog: message.dialog_id ? next : null };
  }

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
            allowForSession: message.allow_for_session,
            denyReason: message.deny_reason,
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
      !permissionDraftEquals(pending.draft, message.old_draft)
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
