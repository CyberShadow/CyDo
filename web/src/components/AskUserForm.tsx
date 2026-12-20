import { createRef, type RefObject } from "preact";
import { useLayoutEffect, useMemo, useRef } from "preact/hooks";
import type {
  AskUserQuestionDraft,
  AskUserQuestionDraftAnswer,
  AskQuestion,
  AskUserQuestionSubmission,
} from "../protocol";
import { normalizeAskUserAnswer } from "../promptDrafts";
import { usePromptDraftSave } from "../usePromptDraftSave";
import { LocalFileContext } from "./LocalFileContext";
import { Markdown } from "./Markdown";

interface Props {
  questions: AskQuestion[];
  /** The action taken here, awaiting the server's reply. */
  sending?: "submit" | "dismiss";
  draft: AskUserQuestionDraft;
  onDraftEdit: (draft: AskUserQuestionDraft) => void;
  onDraftSave: (draft: AskUserQuestionDraft) => void;
  onSubmit: (submission: AskUserQuestionSubmission) => void;
  onAbort: () => void;
  insertTextRef?: RefObject<((text: string) => void) | null>;
}

export function AskUserForm({
  questions,
  sending,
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
  const commentRef = useRef<HTMLTextAreaElement>(null);
  const focusOrder = useRef<(number | "comment")[]>([]);
  const focusOnOpen = useRef<number | null>(null);

  function editAnswer(qi: number, answer: AskUserQuestionDraftAnswer) {
    const answers = draft.answers.slice();
    answers[qi] = normalizeAskUserAnswer(questions[qi]!, answer);
    const next = { ...draft, answers };
    onDraftEdit(next);
    return next;
  }

  const setCustomText = (qi: number, customText: string) => {
    save.later(editAnswer(qi, { ...draft.answers[qi]!, customText }));
  };

  function setComment(comment: string) {
    const next = { ...draft, comment };
    onDraftEdit(next);
    save.later(next);
  }

  function recordFocus(target: number | "comment") {
    focusOrder.current = [
      target,
      ...focusOrder.current.filter((entry) => entry !== target),
    ];
  }

  useLayoutEffect(() => {
    focusOrder.current = focusOrder.current.filter(
      (target) => target === "comment" || draft.answers[target]!.other,
    );
    if (focusOnOpen.current !== null) {
      textareaRefs[focusOnOpen.current]!.current!.focus();
      focusOnOpen.current = null;
    }

    if (!insertTextRef || sending !== undefined) return;
    insertTextRef.current = (quoted) => {
      const target =
        focusOrder.current[0] ??
        draft.answers.findIndex((answer) => answer.other);
      if (target === "comment" || target === -1) {
        insertQuote(commentRef.current!, setComment, quoted);
      } else {
        insertQuote(
          textareaRefs[target]!.current!,
          (value) => {
            setCustomText(target, value);
          },
          quoted,
        );
      }
    };
    return () => {
      insertTextRef.current = null;
    };
  });

  const toggleOption = (qi: number, label: string) => {
    const answer = draft.answers[qi]!;
    const multiSelect = questions[qi]!.multiSelect;
    const selected = new Set(multiSelect ? answer.selectedOptions : []);
    if (selected.has(label)) selected.delete(label);
    else selected.add(label);
    save.now(
      editAnswer(qi, {
        ...answer,
        selectedOptions: [...selected],
        other: multiSelect && answer.other,
      }),
    );
  };

  const toggleOther = (qi: number) => {
    const answer = draft.answers[qi]!;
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
    const answers = draft.answers.map(
      ({ selectedOptions, other, customText }) =>
        other && customText
          ? { selectedOptions, customText }
          : { selectedOptions },
    );
    const { comment } = draft;
    onSubmit({ answers, ...(comment ? { comment } : {}) });
  };

  const hasAnyAnswer = draft.answers.some(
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
              const selected = draft.answers[qi]!.selectedOptions.includes(
                opt.label,
              );
              return (
                <button
                  key={oi}
                  disabled={sending !== undefined}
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
              disabled={sending !== undefined}
              class={`ask-option-btn other ${draft.answers[qi]!.other ? "selected" : ""}`}
              onClick={() => {
                toggleOther(qi);
              }}
            >
              Other
            </button>
            {draft.answers[qi]!.other && (
              <textarea
                class="text-input ask-custom-input"
                disabled={sending !== undefined}
                placeholder="Type your answer..."
                value={draft.answers[qi]!.customText}
                ref={textareaRefs[qi]}
                onFocus={() => {
                  recordFocus(qi);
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
        <textarea
          class="text-input ask-comment-input"
          disabled={sending !== undefined}
          placeholder="Additional notes (optional)"
          rows={1}
          value={draft.comment}
          ref={commentRef}
          onFocus={() => {
            recordFocus("comment");
          }}
          onInput={(e) => {
            setComment(e.currentTarget.value);
          }}
        />
        <button
          class="btn"
          disabled={sending !== undefined}
          onClick={() => {
            save.cancel();
            onAbort();
          }}
        >
          {sending === "dismiss" ? "Sending…" : "Dismiss"}
        </button>
        <button
          class="ask-submit-btn"
          disabled={
            sending !== undefined || (!hasAnyAnswer && draft.comment === "")
          }
          onClick={handleSubmit}
        >
          {sending === "submit" ? "Sending…" : "Submit"}
        </button>
      </div>
    </div>
  );
}

function insertQuote(
  textarea: HTMLTextAreaElement,
  setText: (value: string) => void,
  quoted: string,
) {
  const previous = textarea.value;
  const value = previous ? `${previous.trimEnd()}\n\n${quoted}` : quoted;
  textarea.value = value;
  setText(value);
  textarea.focus();
  textarea.setSelectionRange(value.length, value.length);
  textarea.scrollTop = textarea.scrollHeight;
}
