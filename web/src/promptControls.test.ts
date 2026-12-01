import { expect, it } from "vitest";
import { applyPromptControl, applyPromptDraftUpdate } from "./promptControls";
import type {
  AskUserDraftUpdatedMessage,
  AskUserQuestionControlMessage,
} from "./protocol";
import { makeTaskState } from "./types";

const prompt: AskUserQuestionControlMessage = {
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
  draft: [{ selectedOptions: [], other: true, customText: "Previous" }],
};

const update: AskUserDraftUpdatedMessage = {
  type: "ask_user_draft_updated",
  tid: prompt.tid,
  tool_use_id: prompt.tool_use_id,
  old_draft: structuredClone(prompt.draft),
  new_draft: [{ selectedOptions: [], other: true, customText: "Remote edit" }],
};

const base = makeTaskState(prompt.tid);
const pending = applyPromptControl(base, prompt);
const locallyEdited = applyPromptControl(base, {
  ...prompt,
  draft: [{ selectedOptions: [], other: true, customText: "Local edit" }],
});

it("applies an Ask draft update when the pending id and previous draft match", () => {
  expect(applyPromptDraftUpdate(pending, update).pendingAskUser?.draft).toEqual(
    update.new_draft,
  );
});

it("preserves an Ask draft with a local edit", () => {
  expect(applyPromptDraftUpdate(locallyEdited, update)).toEqual(locallyEdited);
});

it("ignores an Ask draft update for another prompt id", () => {
  expect(
    applyPromptDraftUpdate(pending, { ...update, tool_use_id: "ask-stale" }),
  ).toEqual(pending);
});

it("ignores Ask draft updates after the prompt has cleared", () => {
  const cleared = applyPromptControl(pending, { ...prompt, tool_use_id: "" });
  expect(applyPromptDraftUpdate(cleared, update).pendingAskUser).toBeNull();
});

it("replaces a locally edited Ask draft with the same-id prompt snapshot", () => {
  expect(
    applyPromptControl(locallyEdited, prompt).pendingAskUser?.draft,
  ).toEqual(prompt.draft);
});
