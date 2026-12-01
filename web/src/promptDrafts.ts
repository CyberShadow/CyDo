import type {
  AskUserQuestionDraftAnswer,
  AskUserQuestionItem,
} from "./protocol";

export function askUserDraftEquals(
  a: AskUserQuestionDraftAnswer[],
  b: AskUserQuestionDraftAnswer[],
): boolean {
  return (
    a.length === b.length &&
    a.every((answer, i) => {
      const other = b[i]!;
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
  question: AskUserQuestionItem,
  answer: AskUserQuestionDraftAnswer,
): AskUserQuestionDraftAnswer {
  return {
    ...answer,
    selectedOptions: [
      ...new Set(question.options.map(({ label }) => label)),
    ].filter((label) => answer.selectedOptions.includes(label)),
  };
}
