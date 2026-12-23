import { describe, expect, it, vi } from "vitest";
import {
  applyPromptControl,
  applyPromptDraftUpdate,
  interruptPromptEdits,
  recoverPromptEdits,
  settlePromptDraft,
} from "./promptControls";
import type {
  AgentDialogDraftUpdatedMessage,
  AgentDialogMessage,
} from "./generated/protocol";
import type {
  AskUserDraftUpdatedMessage,
  AskUserQuestionMessage,
  PermissionDraftUpdatedMessage,
  PermissionPromptMessage,
} from "./protocol";
import { makeTaskState, type TaskState } from "./types";

const prompt: AskUserQuestionMessage = {
  type: "ask_user_question",
  tid: 1,
  tool_use_id: "ask-current",
  questions: [
    {
      question: "Which region?",
      header: "Region",
      options: [],
      multiSelect: true,
    },
  ],
  draft: {
    answers: [{ selectedOptions: [], other: true, customText: "Previous" }],
    comment: "",
  },
};

const update: AskUserDraftUpdatedMessage = {
  type: "ask_user_draft_updated",
  tid: prompt.tid,
  tool_use_id: prompt.tool_use_id,
  old_draft: structuredClone(prompt.draft),
  new_draft: {
    answers: [{ selectedOptions: [], other: true, customText: "Remote edit" }],
    comment: "",
  },
};

const base = makeTaskState(prompt.tid);
const pending = applyPromptControl(base, prompt);
const locallyEdited = applyPromptControl(base, {
  ...prompt,
  draft: { ...prompt.draft, comment: "Local comment" },
});

it("applies an Ask draft update when the pending id and previous draft match", () => {
  expect(applyPromptDraftUpdate(pending, update).pendingAskUser?.draft).toEqual(
    update.new_draft,
  );
});

it("preserves an Ask draft with a local answer edit", () => {
  const task = applyPromptControl(base, {
    ...prompt,
    draft: {
      ...prompt.draft,
      answers: [{ selectedOptions: [], other: true, customText: "Local edit" }],
    },
  });
  expect(applyPromptDraftUpdate(task, update)).toEqual(task);
});

it("preserves an Ask draft with a comment-only local edit", () => {
  expect(applyPromptDraftUpdate(locallyEdited, update)).toEqual(locallyEdited);
});

it("ignores an Ask draft update for another prompt id", () => {
  expect(
    applyPromptDraftUpdate(pending, { ...update, tool_use_id: "ask-stale" }),
  ).toEqual(pending);
});

it("ignores Ask draft updates after the prompt has cleared", () => {
  const cleared = applyPromptControl(pending, {
    type: prompt.type,
    tid: prompt.tid,
    tool_use_id: null,
  });
  expect(applyPromptDraftUpdate(cleared, update).pendingAskUser).toBeNull();
});

it("replaces a locally edited Ask draft with the same-id prompt snapshot", () => {
  expect(
    applyPromptControl(locallyEdited, prompt).pendingAskUser?.draft,
  ).toEqual(prompt.draft);
});

const permissionPrompt: PermissionPromptMessage = {
  type: "permission_prompt",
  tid: prompt.tid,
  tool_use_id: "permission-current",
  allow_for_session: false,
  deny_reason: true,
  tool_name: "Bash",
  name: "Bash",
  input: { command: "ls" },
  draft: { reasonOpen: false, reason: "" },
};

const permissionUpdate: PermissionDraftUpdatedMessage = {
  type: "permission_draft_updated",
  tid: permissionPrompt.tid,
  tool_use_id: permissionPrompt.tool_use_id,
  old_draft: { ...permissionPrompt.draft },
  new_draft: { reasonOpen: true, reason: "Remote edit" },
};

const pendingPermission = applyPromptControl(base, permissionPrompt);
const locallyEditedPermission = applyPromptControl(base, {
  ...permissionPrompt,
  draft: { reasonOpen: true, reason: "Local edit" },
});

it("applies a permission draft update when the pending id and previous draft match", () => {
  expect(
    applyPromptDraftUpdate(pendingPermission, permissionUpdate)
      .pendingPermission?.draft,
  ).toEqual(permissionUpdate.new_draft);
});

it.each([
  { reasonOpen: true, reason: "" },
  { reasonOpen: false, reason: "Local edit" },
])("preserves a permission draft with a local edit %o", (draft) => {
  const task = applyPromptControl(base, { ...permissionPrompt, draft });
  expect(applyPromptDraftUpdate(task, permissionUpdate)).toEqual(task);
});

it("ignores a permission draft update for another prompt id", () => {
  expect(
    applyPromptDraftUpdate(pendingPermission, {
      ...permissionUpdate,
      tool_use_id: "permission-stale",
    }),
  ).toEqual(pendingPermission);
});

it("ignores permission draft updates after the prompt has cleared", () => {
  const cleared = applyPromptControl(pendingPermission, {
    type: permissionPrompt.type,
    tid: permissionPrompt.tid,
    tool_use_id: null,
  });
  expect(cleared.pendingPermission).toBeNull();
  expect(applyPromptDraftUpdate(cleared, permissionUpdate)).toEqual(cleared);
});

it("replaces a locally edited permission draft with the same-id prompt snapshot", () => {
  expect(
    applyPromptControl(locallyEditedPermission, permissionPrompt)
      .pendingPermission?.draft,
  ).toEqual(permissionPrompt.draft);
});

it.each([
  { field: "pendingAskUser", prompt, update },
  {
    field: "pendingPermission",
    prompt: permissionPrompt,
    update: permissionUpdate,
  },
] as const)(
  "applies a peer update after settling $field",
  ({ field, prompt, update }) => {
    const clean = applyPromptControl(base, prompt);
    const task = {
      ...clean,
      [field]: { ...clean[field]!, pendingDraftEdit: "c1" },
    };

    expect(applyPromptDraftUpdate(task, update)).toEqual(task);

    const settled = settlePromptDraft(task, "c1");
    expect(settled[field]?.pendingDraftEdit).toBeUndefined();
    expect(applyPromptDraftUpdate(settled, update)[field]?.draft).toEqual(
      update.new_draft,
    );
  },
);

const promptFields = ["pendingAskUser", "pendingPermission"] as const;

it("records the latest unsaved drafts for both prompt kinds", () => {
  const clean = applyPromptControl(pending, permissionPrompt);
  const task = {
    ...clean,
    pendingAskUser: {
      ...clean.pendingAskUser!,
      draft: update.new_draft,
      pendingDraftEdit: "c1",
    },
    pendingPermission: {
      ...clean.pendingPermission!,
      draft: permissionUpdate.new_draft,
      pendingDraftEdit: "c2",
    },
  };
  const previous = {
    pendingAskUser: { promptId: prompt.tool_use_id, draft: prompt.draft },
    pendingPermission: {
      promptId: permissionPrompt.tool_use_id,
      draft: permissionPrompt.draft,
    },
  };

  const interrupted = interruptPromptEdits(task, previous);
  expect(interrupted).toEqual({
    pendingAskUser: { promptId: prompt.tool_use_id, draft: update.new_draft },
    pendingPermission: {
      promptId: permissionPrompt.tool_use_id,
      draft: permissionUpdate.new_draft,
    },
  });
  expect(interrupted?.pendingAskUser?.draft).toBe(update.new_draft);
  expect(interrupted?.pendingPermission?.draft).toBe(
    permissionUpdate.new_draft,
  );
});

it("has no interrupted edits when no prompt was observed or edited", () => {
  expect(interruptPromptEdits(base, undefined)).toBeUndefined();
});

describe.each([
  {
    field: "pendingAskUser",
    otherField: "pendingPermission",
    serverTask: pending,
    localTask: locallyEdited,
    peerDraft: update.new_draft,
  },
  {
    field: "pendingPermission",
    otherField: "pendingAskUser",
    serverTask: pendingPermission,
    localTask: locallyEditedPermission,
    peerDraft: permissionUpdate.new_draft,
  },
] as const)(
  "$field interruption and recovery",
  ({ field, otherField, serverTask, localTask, peerDraft }) => {
    const localPrompt = localTask[field]!;
    const localEdit = {
      promptId: localPrompt.toolUseId,
      draft: localPrompt.draft,
    };
    const interrupted = { [field]: localEdit };

    it("records nothing for a clean prompt", () => {
      expect(interruptPromptEdits(serverTask, undefined)).toBeUndefined();
    });

    it("keeps the previous edit if another disconnect precedes prompt observation", () => {
      expect(interruptPromptEdits(base, interrupted)).toEqual(interrupted);
    });

    it("drops the previous edit when the prompt has cleared", () => {
      const cleared = { ...serverTask, [field]: null };
      expect(interruptPromptEdits(cleared, interrupted)).toBeUndefined();
    });

    it.each([
      { snapshot: "cleared", task: { ...serverTask, [field]: null } },
      { snapshot: "unavailable", task: base },
      {
        snapshot: "replaced",
        task: {
          ...serverTask,
          [field]: { ...serverTask[field]!, toolUseId: "replacement" },
        },
      },
      { snapshot: "already saved", task: structuredClone(localTask) },
    ])("discards the edit for a $snapshot snapshot", ({ task }) => {
      const newCorrelation = vi.fn(() => "c1");
      const result = recoverPromptEdits(
        task,
        interrupted,
        promptFields,
        newCorrelation,
      );

      expect(result.task).toEqual(task);
      expect(result.remaining).toBeUndefined();
      expect(result.writes).toEqual([]);
      expect(newCorrelation).not.toHaveBeenCalled();
    });

    it("restores and resends the local draft over a peer change", () => {
      const task = {
        ...serverTask,
        [field]: { ...serverTask[field]!, draft: peerDraft },
      };

      const result = recoverPromptEdits(
        task,
        interrupted,
        promptFields,
        () => "c1",
      );

      expect(result.task[field]).toEqual({
        ...task[field],
        draft: localEdit.draft,
        pendingDraftEdit: "c1",
      });
      expect(result.writes).toEqual([
        { field, ...localEdit, correlation: "c1" },
      ]);
      expect(result.remaining).toBeUndefined();
    });

    it("keeps the edit when only the other prompt kind was observed", () => {
      const result = recoverPromptEdits(
        base,
        interrupted,
        [otherField],
        () => "c1",
      );

      expect(result.task).toEqual(base);
      expect(result.remaining).toEqual(interrupted);
      expect(result.writes).toEqual([]);
    });

    it("rejects recovery over an existing pending edit", () => {
      const task = {
        ...serverTask,
        [field]: { ...serverTask[field]!, pendingDraftEdit: "live" },
      };

      expect(() =>
        recoverPromptEdits(task, interrupted, promptFields, () => "c1"),
      ).toThrow(/live edit/);
    });

    it("keeps a later edit when the recovery write settles", () => {
      const recovered = recoverPromptEdits(
        serverTask,
        interrupted,
        promptFields,
        () => "c1",
      ).task;
      expect(recovered[field]?.pendingDraftEdit).toBe("c1");
      const later = {
        ...recovered,
        [field]: {
          ...recovered[field]!,
          draft: peerDraft,
          pendingDraftEdit: "c2",
        },
      };

      expect(settlePromptDraft(later, "c1")).toEqual(later);
      const settled = settlePromptDraft(later, "c2");
      expect(settled[field]?.pendingDraftEdit).toBeUndefined();
      expect(settled[field]?.draft).toEqual(peerDraft);
    });
  },
);

describe("a dialog whose answer is being sent", () => {
  const frame = (fields: Partial<AgentDialogMessage> = {}) => ({
    type: "agent_dialog" as const,
    tid: 1,
    dialog_id: "a",
    kind: "form" as const,
    title: "",
    ...fields,
  });
  const sendingAfter = (
    before: Partial<AgentDialogMessage>,
    after: Partial<AgentDialogMessage>,
  ) => {
    const task = applyPromptControl(makeTaskState(1), frame(before));
    return applyPromptControl(
      {
        ...task,
        pendingAgentDialog: {
          ...task.pendingAgentDialog!,
          sending: "submitted",
        },
      },
      frame(after),
    ).pendingAgentDialog?.sending;
  };

  it.each([
    ["stops", { deadline_ms: 5 }, {}],
    [
      "stops after an earlier refusal",
      { deadline_ms: 5, error: "x" },
      { error: "x" },
    ],
  ])("stays sending when the countdown %s", (_name, before, after) => {
    expect(sendingAfter(before, after)).toBe("submitted");
  });

  it.each([
    ["a refusal", {}, { error: "x" }],
    ["the same refusal again", { error: "x" }, { error: "x" }],
    [
      "a refusal during the countdown",
      { deadline_ms: 5 },
      { deadline_ms: 5, error: "x" },
    ],
    ["the next dialog", { deadline_ms: 5 }, { dialog_id: "b" }],
  ])("is no longer sending after %s", (_name, before, after) => {
    expect(sendingAfter(before, after)).toBeUndefined();
  });
});

describe("a form dialog's draft", () => {
  const frame: AgentDialogMessage = {
    type: "agent_dialog",
    tid: 1,
    dialog_id: "form",
    kind: "form",
    title: "",
  };
  const draftUpdate: AgentDialogDraftUpdatedMessage = {
    type: "agent_dialog_draft_updated",
    tid: 1,
    dialog_id: "form",
    old_draft: { name: "old", many: ["a"] },
    new_draft: { name: "new", many: ["a"] },
  };
  const clean = applyPromptControl(base, {
    ...frame,
    draft: { many: ["a"], name: "old" },
  });
  const edit = { name: "mine" };
  const edited: TaskState = {
    ...clean,
    pendingAgentDialog: {
      ...clean.pendingAgentDialog!,
      draft: edit,
      pendingDraftEdit: "c1",
    },
  };
  const draftOf = (task: TaskState) => task.pendingAgentDialog?.draft;

  it("starts empty", () => {
    expect(draftOf(applyPromptControl(base, frame))).toEqual({});
  });

  it("applies an update to the draft it replaces", () => {
    expect(draftOf(applyPromptDraftUpdate(clean, draftUpdate))).toEqual(
      draftUpdate.new_draft,
    );
  });

  it.each<[string, TaskState, Partial<AgentDialogDraftUpdatedMessage>]>([
    ["another previous value", clean, { old_draft: { name: "old" } }],
    [
      "another previous choice",
      clean,
      { old_draft: { name: "old", many: ["b"] } },
    ],
    ["another dialog", clean, { dialog_id: "stale" }],
    ["a pending edit", edited, { old_draft: edit }],
    ["no dialog", base, {}],
  ])("ignores an update for %s", (_name, task, changes) => {
    expect(applyPromptDraftUpdate(task, { ...draftUpdate, ...changes })).toBe(
      task,
    );
  });

  it("keeps a pending edit across a re-sent head", () => {
    const next = applyPromptControl(edited, {
      ...frame,
      draft: { name: "theirs" },
      error: "refused",
    });
    expect(next.pendingAgentDialog).toMatchObject({
      draft: edit,
      pendingDraftEdit: "c1",
      error: "refused",
    });
  });

  it("drops a pending edit when the next dialog is shown", () => {
    const next = applyPromptControl(edited, { ...frame, dialog_id: "next" });
    expect(draftOf(next)).toEqual({});
    expect(next.pendingAgentDialog?.pendingDraftEdit).toBeUndefined();
  });

  it("takes later updates once its write settles", () => {
    const settled = settlePromptDraft(edited, "c1");
    expect(settled.pendingAgentDialog?.pendingDraftEdit).toBeUndefined();
    expect(
      draftOf(
        applyPromptDraftUpdate(settled, { ...draftUpdate, old_draft: edit }),
      ),
    ).toEqual(draftUpdate.new_draft);
  });

  it("recovers an unsaved edit after a reconnect", () => {
    const interrupted = interruptPromptEdits(edited, undefined);
    expect(interrupted).toEqual({
      pendingAgentDialog: { promptId: "form", draft: edit },
    });
    const result = recoverPromptEdits(
      clean,
      interrupted!,
      ["pendingAgentDialog"],
      () => "c2",
    );
    expect(result.task.pendingAgentDialog).toMatchObject({
      draft: edit,
      pendingDraftEdit: "c2",
    });
    expect(result.writes).toEqual([
      {
        field: "pendingAgentDialog",
        promptId: "form",
        draft: edit,
        correlation: "c2",
      },
    ]);
    expect(result.remaining).toBeUndefined();
  });

  it("discards an unsaved edit when another dialog took its place", () => {
    const replaced = applyPromptControl(base, { ...frame, dialog_id: "next" });
    const result = recoverPromptEdits(
      replaced,
      interruptPromptEdits(edited, undefined)!,
      ["pendingAgentDialog"],
      () => "c2",
    );
    expect(result.task).toBe(replaced);
    expect(result.writes).toEqual([]);
    expect(result.remaining).toBeUndefined();
  });
});
