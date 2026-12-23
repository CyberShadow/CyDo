import type {
  AgentDialogDraftUpdatedMessage,
  AskUserDraftUpdatedMessage,
  AskUserQuestionDraft,
  ControlMessage,
  PermissionDraftUpdatedMessage,
  PermissionPromptDraft,
} from "./protocol";
import type { AgentDialogMessage } from "./generated/protocol";
import {
  agentDialogDraftEquals,
  askUserDraftEquals,
  permissionDraftEquals,
} from "./promptDrafts";
import type { AgentDialogDraft, PendingAgentDialog, TaskState } from "./types";

type PromptDrafts = {
  pendingAskUser: AskUserQuestionDraft;
  pendingPermission: PermissionPromptDraft;
  pendingAgentDialog: AgentDialogDraft;
};

export type PromptField = keyof PromptDrafts;

const draftEquals: {
  [Field in PromptField]: (
    a: PromptDrafts[Field],
    b: PromptDrafts[Field],
  ) => boolean;
} = {
  pendingAskUser: askUserDraftEquals,
  pendingPermission: permissionDraftEquals,
  pendingAgentDialog: agentDialogDraftEquals,
};

type PromptEdit<Draft> = { promptId: string; draft: Draft };
type LivePrompt<Draft> = { draft: Draft; pendingDraftEdit?: string };

export type InterruptedPromptEdits = {
  [Field in PromptField]?: PromptEdit<PromptDrafts[Field]>;
};

/** A new draft for one kind of prompt. */
export type PromptDraftChange = {
  [Field in PromptField]: { field: Field; draft: PromptDrafts[Field] };
}[PromptField];

export type PromptDraftWrite = PromptDraftChange & {
  promptId: string;
  correlation: string;
};

export const promptFields = Object.keys(draftEquals) as PromptField[];

/** A task's pending prompt of one kind, by the ID its requests name. */
export function livePrompt<Field extends PromptField>(
  task: TaskState,
  field: Field,
): (LivePrompt<PromptDrafts[Field]> & { promptId: string }) | null | undefined {
  const prompt = task[field];
  if (!prompt) return prompt;
  return {
    promptId: "dialog_id" in prompt ? prompt.dialog_id : prompt.toolUseId,
    draft: prompt.draft as PromptDrafts[Field],
    pendingDraftEdit: prompt.pendingDraftEdit,
  };
}

/** The task with a new draft state on its pending prompt of one kind. */
export function withPromptDraft<Field extends PromptField>(
  task: TaskState,
  field: Field,
  state: LivePrompt<PromptDrafts[Field]>,
): TaskState {
  return { ...task, [field]: { ...task[field]!, ...state } };
}

/** The pending prompts a history reset carries over: all that hold a draft, or
 * only those with an edit still being written. A dialog without a draft comes
 * back from the snapshot alone. */
export function carriedPrompts(
  task: TaskState,
  which: "all" | "unsaved",
): Pick<TaskState, PromptField> {
  return Object.fromEntries(
    promptFields.map((field) => [
      field,
      (
        which === "all"
          ? field !== "pendingAgentDialog" ||
            task.pendingAgentDialog?.kind === "form"
          : task[field]?.pendingDraftEdit
      )
        ? task[field]
        : undefined,
    ]),
  ) as Pick<TaskState, PromptField>;
}

export function interruptPromptEdits(
  task: TaskState,
  previous: InterruptedPromptEdits | undefined,
): InterruptedPromptEdits | undefined {
  const interrupted = Object.fromEntries(
    promptFields.flatMap((field) => {
      const prompt = livePrompt(task, field);
      const edit =
        prompt === undefined
          ? previous?.[field]
          : prompt?.pendingDraftEdit
            ? { promptId: prompt.promptId, draft: prompt.draft }
            : undefined;
      return edit ? [[field, edit]] : [];
    }),
  ) as InterruptedPromptEdits;
  if (Object.keys(interrupted).length) return interrupted;
}

export function recoverPromptEdits(
  task: TaskState,
  interrupted: InterruptedPromptEdits,
  fields: readonly PromptField[],
  newCorrelation: () => string,
) {
  const remaining = Object.fromEntries(
    Object.entries(interrupted).filter(
      ([field]) => !fields.includes(field as PromptField),
    ),
  ) as InterruptedPromptEdits;
  const writes: PromptDraftWrite[] = [];

  const recover = <Field extends PromptField>(
    field: Field,
    edit: PromptEdit<PromptDrafts[Field]> | undefined,
  ) => {
    if (!edit) return;
    const prompt = livePrompt(task, field);
    if (prompt?.pendingDraftEdit !== undefined)
      throw new Error("Cannot recover an interrupted edit over a live edit");
    if (
      prompt?.promptId !== edit.promptId ||
      draftEquals[field](prompt.draft, edit.draft)
    )
      return;
    const correlation = newCorrelation();
    task = withPromptDraft(task, field, {
      draft: edit.draft,
      pendingDraftEdit: correlation,
    });
    writes.push({ field, ...edit, correlation } as PromptDraftWrite);
  };
  fields.forEach((field) => {
    recover(field, interrupted[field]);
  });

  return {
    task,
    remaining: Object.keys(remaining).length ? remaining : undefined,
    writes,
  };
}

function retainPromptDraft<Draft>(
  previous: LivePrompt<Draft> | null | undefined,
  previousId: string | undefined,
  promptId: string,
  draft: Draft,
) {
  return previousId === promptId && previous?.pendingDraftEdit
    ? { draft: previous.draft, pendingDraftEdit: previous.pendingDraftEdit }
    : { draft };
}

/** The dialog a frame shows, keeping an edit still being written. */
export function shownAgentDialog(
  previous: PendingAgentDialog | null | undefined,
  message: AgentDialogMessage,
): PendingAgentDialog {
  return {
    ...message,
    ...retainPromptDraft(
      previous,
      previous?.dialog_id,
      message.dialog_id,
      message.draft ?? {},
    ),
  };
}

// A write result, successful or refused, settles its own edit only.
export function settlePromptDraft(
  task: TaskState,
  correlationId: string,
): TaskState {
  for (const field of promptFields) {
    const prompt = livePrompt(task, field);
    if (prompt?.pendingDraftEdit === correlationId)
      return withPromptDraft(task, field, {
        draft: prompt.draft,
        pendingDraftEdit: undefined,
      });
  }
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
    const next = shownAgentDialog(shown, message);
    return {
      ...task,
      pendingAgentDialog: !message.dialog_id
        ? null
        : counting && shown.sending
          ? { ...next, sending: shown.sending }
          : next,
    };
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
                task.pendingAskUser?.toolUseId,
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
              task.pendingPermission?.toolUseId,
              tool_use_id,
              message.draft,
            ),
          }
        : null,
  };
}

export function applyPromptDraftUpdate(
  task: TaskState,
  message:
    | AskUserDraftUpdatedMessage
    | PermissionDraftUpdatedMessage
    | AgentDialogDraftUpdatedMessage,
): TaskState {
  const apply = <Field extends PromptField>(
    field: Field,
    promptId: string,
    oldDraft: PromptDrafts[Field],
    newDraft: PromptDrafts[Field],
  ) => {
    const pending = livePrompt(task, field);
    if (
      pending?.promptId !== promptId ||
      pending.pendingDraftEdit ||
      !draftEquals[field](pending.draft, oldDraft)
    )
      return task;
    return withPromptDraft(task, field, { draft: newDraft });
  };
  switch (message.type) {
    case "ask_user_draft_updated":
      return apply(
        "pendingAskUser",
        message.tool_use_id,
        message.old_draft,
        message.new_draft,
      );
    case "permission_draft_updated":
      return apply(
        "pendingPermission",
        message.tool_use_id,
        message.old_draft,
        message.new_draft,
      );
    case "agent_dialog_draft_updated":
      return apply(
        "pendingAgentDialog",
        message.dialog_id,
        message.old_draft,
        message.new_draft,
      );
  }
}
