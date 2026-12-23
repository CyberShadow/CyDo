import type { AgentDialogDraft } from "./types";
import type {
  AskUserQuestionDraft,
  AskUserQuestionDraftAnswer,
  AskQuestion,
  PermissionPromptDraft,
} from "./protocol";

export function permissionDraftEquals(
  a: PermissionPromptDraft,
  b: PermissionPromptDraft,
): boolean {
  return a.reasonOpen === b.reasonOpen && a.reason === b.reason;
}

export function agentDialogDraftEquals(
  a: AgentDialogDraft,
  b: AgentDialogDraft,
): boolean {
  const keys = Object.keys(a);
  return (
    keys.length === Object.keys(b).length &&
    keys.every(
      (key) =>
        Object.hasOwn(b, key) &&
        JSON.stringify(a[key]) === JSON.stringify(b[key]),
    )
  );
}

export function askUserDraftEquals(
  a: AskUserQuestionDraft,
  b: AskUserQuestionDraft,
): boolean {
  return (
    a.comment === b.comment &&
    a.answers.length === b.answers.length &&
    a.answers.every((answer, i) => {
      const other = b.answers[i]!;
      return (
        answer.other === other.other &&
        answer.customText === other.customText &&
        answer.selectedOptions.length === other.selectedOptions.length &&
        answer.selectedOptions.every(
          (label, j) => label === other.selectedOptions[j],
        )
      );
    })
  );
}

export function normalizeAskUserAnswer(
  question: AskQuestion,
  answer: AskUserQuestionDraftAnswer,
): AskUserQuestionDraftAnswer {
  return {
    ...answer,
    selectedOptions: [
      ...new Set(question.options.map(({ label }) => label)),
    ].filter((label) => answer.selectedOptions.includes(label)),
  };
}
