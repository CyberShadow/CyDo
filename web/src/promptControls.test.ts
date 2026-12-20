import { expect, it } from "vitest";
import {
  applyPromptControl,
  applyPromptDraftUpdate,
  settlePromptDraft,
} from "./promptControls";
import type {
  AskUserDraftUpdatedMessage,
  AskUserQuestionMessage,
  PermissionDraftUpdatedMessage,
  PermissionPromptMessage,
} from "./protocol";
import { makeTaskState } from "./types";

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
