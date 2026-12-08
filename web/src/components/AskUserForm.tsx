import { createRef, type RefObject } from "preact";
import { useLayoutEffect, useMemo, useRef } from "preact/hooks";
import type {
  AskUserQuestionDraftAnswer,
  AskUserQuestionItem,
  AskUserQuestionSubmittedAnswer,
} from "../protocol";
import { normalizeAskUserAnswer } from "../promptDrafts";
import { usePromptDraftSave } from "../usePromptDraftSave";
import { LocalFileContext } from "./LocalFileContext";
import { Markdown } from "./Markdown";

interface Props {
  questions: AskUserQuestionItem[];
  draft: AskUserQuestionDraftAnswer[];
  onDraftEdit: (draft: AskUserQuestionDraftAnswer[]) => void;
  onDraftSave: (draft: AskUserQuestionDraftAnswer[]) => void;
  onSubmit: (answers: AskUserQuestionSubmittedAnswer[]) => void;
  onAbort: () => void;
  insertTextRef?: RefObject<((text: string) => void) | null>;
}

export function AskUserForm({
  questions,
  draft,
  onDraftEdit,
  onDraftSave,
  onSubmit,
  onAbort,
  insertTextRef,
}: Props) {
  const save = usePromptDraftSave(draft, onDraftSave);
  const textareaRefs = useMemo(
    () =>
      Array.from({ length: questions.length }, () =>
        createRef<HTMLTextAreaElement>(),
      ),
    [questions.length],
  );
  const focusOrder = useRef<number[]>([]);
  const focusOnOpen = useRef<number | null>(null);

  function editAnswer(qi: number, answer: AskUserQuestionDraftAnswer) {
    const next = draft.slice();
    next[qi] = normalizeAskUserAnswer(questions[qi]!, answer);
    onDraftEdit(next);
    return next;
  }

  const setCustomText = (qi: number, customText: string) => {
    save.later(editAnswer(qi, { ...draft[qi]!, customText }));
  };

  useLayoutEffect(() => {
    focusOrder.current = focusOrder.current.filter((qi) => draft[qi]!.other);
    if (focusOnOpen.current !== null) {
      textareaRefs[focusOnOpen.current]!.current!.focus();
      focusOnOpen.current = null;
    }

    if (!insertTextRef || !draft.some((answer) => answer.other)) return;
    insertTextRef.current = (quoted) => {
      const qi =
        focusOrder.current[0] ?? draft.findIndex((answer) => answer.other);
      const textarea = textareaRefs[qi]!.current!;
      const previous = textarea.value;
      const value = previous ? `${previous.trimEnd()}\n\n${quoted}` : quoted;
      textarea.value = value;
      setCustomText(qi, value);
      textarea.focus();
      textarea.setSelectionRange(value.length, value.length);
      textarea.scrollTop = textarea.scrollHeight;
    };
    return () => {
      insertTextRef.current = null;
    };
  });

  const toggleOption = (qi: number, label: string) => {
    const answer = draft[qi]!;
    const multiSelect = questions[qi]!.multiSelect;
    const selected = new Set(multiSelect ? answer.selectedOptions : []);
    if (selected.has(label)) selected.delete(label);
    else selected.add(label);
    save.now(
      editAnswer(qi, {
        ...answer,
        selectedOptions: [...selected],
        other: Boolean(multiSelect && answer.other),
      }),
    );
  };

  const toggleOther = (qi: number) => {
    const answer = draft[qi]!;
    const multiSelect = questions[qi]!.multiSelect;
    const other = multiSelect ? !answer.other : true;
    if (other && !answer.other) focusOnOpen.current = qi;
    save.now(
      editAnswer(qi, {
        ...answer,
        selectedOptions: multiSelect ? answer.selectedOptions : [],
        other,
      }),
    );
  };

  const handleSubmit = () => {
    save.cancel();
    onSubmit(
      draft.map(({ selectedOptions, other, customText }) =>
        other && customText
          ? { selectedOptions, customText }
          : { selectedOptions },
      ),
    );
  };

  const hasAnyAnswer = draft.some(
    ({ selectedOptions, other, customText }) =>
      selectedOptions.length || (other && customText),
  );

  return (
    <div class="ask-user-form">
      {questions.map((q, qi) => (
        <div key={qi} class="ask-user-form-question">
          <div data-quotable>
            <div class="ask-question-header">{q.header}</div>
            <Markdown text={q.question} class="ask-question-text" />
          </div>
          <div class="ask-options-interactive">
            {q.options.map((opt, oi) => {
              const selected = draft[qi]!.selectedOptions.includes(opt.label);
              return (
                <button
                  key={oi}
                  class={`ask-option-btn ${selected ? "selected" : ""}`}
                  onClick={() => {
                    toggleOption(qi, opt.label);
                  }}
                >
                  <span class="ask-option-label">{opt.label}</span>
                  {opt.description && (
                    <LocalFileContext.Provider value={null}>
                      <Markdown
                        text={opt.description}
                        class="ask-option-desc"
                        enableSourceToggle={false}
                      />
                    </LocalFileContext.Provider>
                  )}
                </button>
              );
            })}
            <button
              class={`ask-option-btn other ${draft[qi]!.other ? "selected" : ""}`}
              onClick={() => {
                toggleOther(qi);
              }}
            >
              Other
            </button>
            {draft[qi]!.other && (
              <textarea
                class="text-input ask-custom-input"
                placeholder="Type your answer..."
                value={draft[qi]!.customText}
                ref={textareaRefs[qi]}
                onFocus={() => {
                  focusOrder.current = [
                    qi,
                    ...focusOrder.current.filter((index) => index !== qi),
                  ];
                }}
                onInput={(e) => {
                  setCustomText(qi, e.currentTarget.value);
                }}
              />
            )}
          </div>
        </div>
      ))}
      <div class="ask-submit-row">
        <button
          class="btn"
          onClick={() => {
            save.cancel();
            onAbort();
          }}
        >
          Dismiss
        </button>
        <button
          class="ask-submit-btn"
          disabled={!hasAnyAnswer}
          onClick={handleSubmit}
        >
          Submit
        </button>
      </div>
    </div>
  );
}
