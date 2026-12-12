// @vitest-environment jsdom
import { createRef } from "preact";
import { useState } from "preact/hooks";
import { act } from "preact/test-utils";
import { afterEach, expect, it, vi } from "vitest";
import type { AskUserQuestionDraft, AskQuestion } from "../protocol";
import { ownedRoots } from "../test-support/preactAct";
import { AskUserForm } from "./AskUserForm";
import { LocalFileContext } from "./LocalFileContext";

const roots = ownedRoots();
type AskUserFormProps = Parameters<typeof AskUserForm>[0];

function ControlledAskUserForm(
  props: Omit<AskUserFormProps, "draft" | "onDraftEdit" | "onDraftSave"> & {
    onDraftEdit?: AskUserFormProps["onDraftEdit"];
    onDraftSave?: AskUserFormProps["onDraftSave"];
    snapshot?: AskUserQuestionDraft;
    initialDraft?: AskUserQuestionDraft;
  },
) {
  const [draft, setDraft] = useState<AskUserQuestionDraft>(
    () =>
      props.initialDraft ?? {
        comment: "",
        answers: props.questions.map(() => ({
          selectedOptions: [],
          other: false,
          customText: "",
        })),
      },
  );
  return (
    <AskUserForm
      {...props}
      draft={props.snapshot ?? draft}
      onDraftEdit={(next) => {
        setDraft(next);
        props.onDraftEdit?.(next);
      }}
      onDraftSave={props.onDraftSave ?? (() => {})}
    />
  );
}

it("selects an option when its inert local file label is clicked", async () => {
  const root = roots.create();
  const onSubmit = vi.fn();
  const onAbort = vi.fn();
  const openInFileViewer = vi.fn();
  const access = { tid: 7, baseDir: "/w", ancestorPaths: [], openInFileViewer };
  await act(() => {
    roots.render(
      <LocalFileContext.Provider value={access}>
        <ControlledAskUserForm
          questions={[
            {
              multiSelect: false,
              question: "Pick a report",
              header: "Report",
              options: [
                { label: "First", description: "![Report](report.md)" },
              ],
            },
          ]}
          onSubmit={onSubmit}
          onAbort={onAbort}
        />
      </LocalFileContext.Provider>,
      root,
    );
  });

  const option = root.querySelector(".ask-option-btn")!;
  const label = option.querySelector<HTMLElement>(".local-file-link-inert")!;
  expect(label.textContent).toBe("Report");
  expect(option.querySelector("a, button, figure")).toBeNull();

  await act(() => {
    label.click();
  });

  expect(option.classList.contains("selected")).toBe(true);
  expect(option.querySelector("a, button, figure")).toBeNull();
  expect(openInFileViewer).not.toHaveBeenCalled();
  expect(onSubmit).not.toHaveBeenCalled();
  expect(onAbort).not.toHaveBeenCalled();
});

function renderQuoteForm(snapshot?: AskUserQuestionDraft) {
  const root = roots.create();
  const insertTextRef = createRef<(text: string) => void>();
  const onSubmit = vi.fn();
  roots.render(
    <ControlledAskUserForm
      questions={["First", "Second"].map((header) => ({
        question: `${header} question`,
        header,
        options: [{ label: "Standard", description: "" }],
        multiSelect: true,
      }))}
      onSubmit={onSubmit}
      onAbort={() => {}}
      insertTextRef={insertTextRef}
      initialDraft={snapshot}
    />,
    root,
  );
  const others = root.querySelectorAll<HTMLButtonElement>("button.other");
  const inputs = () =>
    root.querySelectorAll<HTMLTextAreaElement>(".ask-custom-input");
  return { root, insertTextRef, onSubmit, others, inputs };
}

it("quotes into notes when no Other answer is open", async () => {
  const { root, insertTextRef, inputs } = renderQuoteForm();
  const comment =
    root.querySelector<HTMLTextAreaElement>(".ask-comment-input")!;
  expect(inputs()).toHaveLength(0);
  expect(insertTextRef.current).toBeTypeOf("function");

  const quote = "> Quote\n\n";
  await act(() => {
    insertTextRef.current!(quote);
  });
  expect(comment.value).toBe(quote);
  expect(document.activeElement).toBe(comment);
  expect(comment.selectionStart).toBe(quote.length);
  expect(comment.selectionEnd).toBe(quote.length);
});

it("quotes into the first restored Other answer when no field was focused", async () => {
  const { root, insertTextRef, inputs } = renderQuoteForm({
    answers: [
      { selectedOptions: [], other: true, customText: "" },
      { selectedOptions: [], other: true, customText: "" },
    ],
    comment: "",
  });
  const [first, second] = inputs();
  await act(() => {
    insertTextRef.current!("> Restored question");
  });
  expect(first!.value).toBe("> Restored question");
  expect(second!.value).toBe("");
  expect(
    root.querySelector<HTMLTextAreaElement>(".ask-comment-input")?.value,
  ).toBe("");
});

it("quotes into whichever of Notes and Other was focused most recently", async () => {
  const { root, insertTextRef, others, inputs } = renderQuoteForm();
  const comment =
    root.querySelector<HTMLTextAreaElement>(".ask-comment-input")!;
  await act(() => {
    others[0]!.click();
  });
  const other = inputs()[0]!;
  await act(() => {
    comment.focus();
    insertTextRef.current!("> Notes");
  });
  expect(comment.value).toBe("> Notes");
  expect(other.value).toBe("");

  await act(() => {
    other.focus();
    insertTextRef.current!("> Other");
  });
  expect(other.value).toBe("> Other");
  expect(comment.value).toBe("> Notes");
});

it("appends the exact quote to the only open Other answer", async () => {
  const { root, insertTextRef, onSubmit, others, inputs } = renderQuoteForm();
  await act(() => {
    others[1]!.click();
  });
  const input = inputs()[0]!;
  await act(() => {
    input.value = "Existing text  ";
    input.dispatchEvent(new Event("input", { bubbles: true }));
    input.setSelectionRange(0, 8);
  });

  await act(() => {
    insertTextRef.current!("> quote\n\n");
  });
  expect(input.value).toBe("Existing text\n\n> quote\n\n");

  await act(() => {
    root.querySelector<HTMLButtonElement>(".ask-submit-btn")!.click();
  });
  expect(onSubmit.mock.calls).toStrictEqual([
    [
      {
        answers: [
          { selectedOptions: [] },
          { selectedOptions: [], customText: "Existing text\n\n> quote\n\n" },
        ],
      },
    ],
  ]);
});

it("quotes into the most recently focused Other answer", async () => {
  const { insertTextRef, others, inputs } = renderQuoteForm();
  await act(() => {
    others[0]!.click();
  });
  await act(() => {
    others[1]!.click();
  });
  const [first, second] = inputs();
  expect(document.activeElement).toBe(second);

  await act(() => {
    insertTextRef.current!("> Autofocused\n\n");
  });
  expect(first!.value).toBe("");
  expect(second!.value).toBe("> Autofocused\n\n");

  await act(() => {
    first!.focus();
  });
  await act(() => {
    insertTextRef.current!("> Refocused\n\n");
  });
  expect(first!.value).toBe("> Refocused\n\n");
  expect(second!.value).toBe("> Autofocused\n\n");
});

it("falls back to the remaining Other answer when the focused one closes", async () => {
  const { insertTextRef, others, inputs } = renderQuoteForm();
  await act(() => {
    others[0]!.click();
  });
  await act(() => {
    others[1]!.click();
  });
  const [first, second] = inputs();
  await act(() => {
    first!.focus();
  });
  await act(() => {
    others[0]!.click();
  });

  await act(() => {
    insertTextRef.current!("> Fallback\n\n");
  });
  expect(second!.value).toBe("> Fallback\n\n");
});

function renderSubmissionForm(questions: AskQuestion[]) {
  const onDraftSave = vi.fn();
  const onDraftEdit = vi.fn();
  const root = roots.create();
  const onSubmit = vi.fn<AskUserFormProps["onSubmit"]>();
  const render = (snapshot?: AskUserQuestionDraft) => {
    roots.render(
      <ControlledAskUserForm
        questions={questions}
        onDraftEdit={onDraftEdit}
        onDraftSave={onDraftSave}
        onSubmit={onSubmit}
        onAbort={() => {}}
        snapshot={snapshot}
      />,
      root,
    );
  };
  render();
  const click = (label: string) =>
    act(() => {
      [...root.querySelectorAll("button")]
        .find(
          (button) =>
            (button.querySelector(".ask-option-label")?.textContent ??
              button.textContent) === label,
        )!
        .click();
    });
  const typeInto = (selector: string, value: string) =>
    act(() => {
      const input = root.querySelector<HTMLTextAreaElement>(selector)!;
      input.value = value;
      input.dispatchEvent(new Event("input", { bubbles: true }));
    });
  return {
    root,
    click,
    typeOther: (value: string) => typeInto(".ask-custom-input", value),
    typeComment: (value: string) => typeInto(".ask-comment-input", value),
    onSubmit,
    onDraftEdit,
    onDraftSave,
    render,
  };
}

const regions = {
  multiSelect: false,
  header: "Regions",
  question: "Which regions?",
  options: ["West", "East, Central", 'Quote "this". Done'].map((label) => ({
    label,
    description: "",
  })),
};

it("submits multi-select labels in option order with separate custom text", async () => {
  const { click, typeOther, onSubmit } = renderSubmissionForm([
    { ...regions, multiSelect: true },
  ]);
  await click('Quote "this". Done');
  await click("East, Central");
  await click("Other");
  await typeOther('a ". b\n- x');
  await click("Submit");

  expect(onSubmit.mock.calls).toStrictEqual([
    [
      {
        answers: [
          {
            selectedOptions: ["East, Central", 'Quote "this". Done'],
            customText: 'a ". b\n- x',
          },
        ],
      },
    ],
  ]);
});

it("submits a selected label once when two options share it", async () => {
  const { click, onSubmit } = renderSubmissionForm([
    {
      ...regions,
      options: [
        { label: "Same", description: "First option" },
        { label: "Same", description: "Second option" },
      ],
    },
  ]);
  await click("Same");
  await click("Submit");

  expect(onSubmit.mock.calls).toStrictEqual([
    [{ answers: [{ selectedOptions: ["Same"] }] }],
  ]);
  expect(Object.hasOwn(onSubmit.mock.calls[0]![0], "comment")).toBe(false);
});

it("omits custom text when a single-select option replaces Other", async () => {
  const { click, typeOther, onSubmit } = renderSubmissionForm([regions]);
  await click("Other");
  await typeOther("Discard this");
  await click("West");
  await click("Submit");

  expect(onSubmit.mock.calls).toStrictEqual([
    [{ answers: [{ selectedOptions: ["West"] }] }],
  ]);
});

it("clears a single-select option when Other is chosen", async () => {
  const { click, typeOther, onSubmit } = renderSubmissionForm([regions]);
  await click("West");
  await click("Other");
  await typeOther("Elsewhere");
  await click("Submit");

  expect(onSubmit.mock.calls).toStrictEqual([
    [{ answers: [{ selectedOptions: [], customText: "Elsewhere" }] }],
  ]);
});

it("keeps the position of an unanswered question", async () => {
  const { click, onSubmit } = renderSubmissionForm([
    regions,
    {
      multiSelect: false,
      header: "Timing",
      question: "When?",
      options: [{ label: "Tomorrow", description: "" }],
    },
  ]);
  await click("Tomorrow");
  await click("Submit");

  expect(onSubmit.mock.calls).toStrictEqual([
    [{ answers: [{ selectedOptions: [] }, { selectedOptions: ["Tomorrow"] }] }],
  ]);
});

it("renders an open Other answer and selected option from the draft", () => {
  const root = roots.create();
  roots.render(
    <AskUserForm
      questions={[{ ...regions, multiSelect: true }]}
      draft={{
        answers: [
          {
            selectedOptions: ["East, Central"],
            other: true,
            customText: "Remote",
          },
        ],
        comment: "",
      }}
      onDraftEdit={vi.fn()}
      onDraftSave={vi.fn()}
      onSubmit={vi.fn()}
      onAbort={vi.fn()}
    />,
    root,
  );

  expect(
    root.querySelector(".ask-option-btn.selected .ask-option-label")
      ?.textContent,
  ).toBe("East, Central");
  expect(
    root.querySelector("button.other")?.classList.contains("selected"),
  ).toBe(true);
  expect(
    root.querySelector<HTMLTextAreaElement>(".ask-custom-input")?.value,
  ).toBe("Remote");
  expect(
    root.querySelector<HTMLButtonElement>(".ask-submit-btn")?.disabled,
  ).toBe(false);
});

it("saves each option click immediately in question option order", async () => {
  const { click, onDraftSave } = renderSubmissionForm([
    { ...regions, multiSelect: true },
  ]);
  await click('Quote "this". Done');
  expect(onDraftSave).toHaveBeenNthCalledWith(1, {
    answers: [
      { selectedOptions: ['Quote "this". Done'], other: false, customText: "" },
    ],
    comment: "",
  });
  await click("West");
  expect(onDraftSave).toHaveBeenNthCalledWith(2, {
    answers: [
      {
        selectedOptions: ["West", 'Quote "this". Done'],
        other: false,
        customText: "",
      },
    ],
    comment: "",
  });
  expect(onDraftSave).toHaveBeenCalledTimes(2);
});

it("saves single-select option clicks with Other closed and its text retained", async () => {
  const { click, typeOther, onDraftSave } = renderSubmissionForm([regions]);
  await click("Other");
  expect(onDraftSave).toHaveBeenCalledExactlyOnceWith({
    answers: [{ selectedOptions: [], other: true, customText: "" }],
    comment: "",
  });
  await typeOther("Keep this for later");
  await click("West");
  expect(onDraftSave).toHaveBeenNthCalledWith(2, {
    answers: [
      {
        selectedOptions: ["West"],
        other: false,
        customText: "Keep this for later",
      },
    ],
    comment: "",
  });
  expect(onDraftSave).toHaveBeenCalledTimes(2);
});

afterEach(() => {
  vi.useRealTimers();
});

it("saves only the latest text after 500 ms without typing", async () => {
  vi.useFakeTimers();
  const { click, typeOther, onDraftSave } = renderSubmissionForm([regions]);
  await click("Other");
  onDraftSave.mockClear();

  await typeOther("First");
  await act(() => {
    vi.advanceTimersByTime(300);
  });
  await typeOther("Latest");
  await act(() => {
    vi.advanceTimersByTime(499);
  });
  expect(onDraftSave).not.toHaveBeenCalled();

  await act(() => {
    vi.advanceTimersByTime(1);
  });
  expect(onDraftSave).toHaveBeenCalledExactlyOnceWith({
    answers: [{ selectedOptions: [], other: true, customText: "Latest" }],
    comment: "",
  });
});

it("cancels the queued text save when a snapshot replaces the displayed draft", async () => {
  vi.useFakeTimers();
  const { root, click, typeOther, onDraftSave, render } = renderSubmissionForm([
    regions,
  ]);
  await click("Other");
  onDraftSave.mockClear();
  await typeOther("Superseded");
  expect(
    root.querySelector<HTMLTextAreaElement>(".ask-custom-input")?.value,
  ).toBe("Superseded");

  render({
    answers: [{ selectedOptions: [], other: true, customText: "Restored" }],
    comment: "",
  });

  expect(
    root.querySelector<HTMLTextAreaElement>(".ask-custom-input")?.value,
  ).toBe("Restored");
  await act(() => {
    vi.advanceTimersByTime(500);
  });
  expect(onDraftSave).not.toHaveBeenCalled();
});

it("flushes unsaved text on unmount", async () => {
  vi.useFakeTimers();
  const { root, click, typeOther, onDraftSave } = renderSubmissionForm([
    regions,
  ]);
  await click("Other");
  onDraftSave.mockClear();
  await typeOther("Pending");
  expect(onDraftSave).not.toHaveBeenCalled();

  roots.render(null, root);
  expect(onDraftSave).toHaveBeenCalledExactlyOnceWith({
    answers: [{ selectedOptions: [], other: true, customText: "Pending" }],
    comment: "",
  });
  await act(() => {
    vi.advanceTimersByTime(500);
  });
  expect(onDraftSave).toHaveBeenCalledTimes(1);
});

it("submits current text and cancels its pending draft save", async () => {
  vi.useFakeTimers();
  const { root, click, typeOther, onDraftSave, onSubmit } =
    renderSubmissionForm([regions]);
  await click("Other");
  onDraftSave.mockClear();
  await typeOther("Submit this");
  await click("Submit");

  expect(onSubmit).toHaveBeenCalledExactlyOnceWith({
    answers: [{ selectedOptions: [], customText: "Submit this" }],
  });
  roots.render(null, root);
  await act(() => {
    vi.advanceTimersByTime(500);
  });
  expect(onDraftSave).not.toHaveBeenCalled();
});

it("leaves focus in place when a remote draft opens Other", () => {
  const root = roots.create();
  const externalInput = document.createElement("input");
  root.before(externalInput);
  const renderDraft = (other: boolean) => {
    roots.render(
      <AskUserForm
        questions={[regions]}
        draft={{
          answers: [{ selectedOptions: [], other, customText: "Remote" }],
          comment: "",
        }}
        onDraftEdit={vi.fn()}
        onDraftSave={vi.fn()}
        onSubmit={vi.fn()}
        onAbort={vi.fn()}
      />,
      root,
    );
  };

  try {
    renderDraft(false);
    externalInput.focus();
    expect(document.activeElement).toBe(externalInput);
    renderDraft(true);
    expect(
      root.querySelector<HTMLTextAreaElement>(".ask-custom-input")?.value,
    ).toBe("Remote");
    expect(document.activeElement).toBe(externalInput);
  } finally {
    externalInput.remove();
  }
});

it("places the notes field before Dismiss in the submit row", () => {
  const { root } = renderSubmissionForm([regions]);
  const row = root.querySelector(".ask-submit-row")!;
  const comment = row.querySelector<HTMLTextAreaElement>(".ask-comment-input")!;
  expect(comment.placeholder).toBe("Additional notes (optional)");
  expect(comment.nextElementSibling?.textContent.trim()).toBe("Dismiss");
  expect(root.querySelector(".ask-custom-input")).toBeNull();
});

it("publishes notes immediately and saves the draft after typing stops", async () => {
  vi.useFakeTimers();
  const { click, typeComment, onDraftEdit, onDraftSave } = renderSubmissionForm(
    [regions],
  );
  await click("West");
  const answers = [{ selectedOptions: ["West"], other: false, customText: "" }];
  onDraftSave.mockClear();
  onDraftEdit.mockClear();

  await typeComment("First");
  expect(onDraftEdit).toHaveBeenCalledExactlyOnceWith({
    answers,
    comment: "First",
  });
  await act(() => {
    vi.advanceTimersByTime(300);
  });
  await typeComment("Latest");
  expect(onDraftEdit).toHaveBeenLastCalledWith({ answers, comment: "Latest" });
  await act(() => {
    vi.advanceTimersByTime(499);
  });
  expect(onDraftSave).not.toHaveBeenCalled();
  await act(() => {
    vi.advanceTimersByTime(1);
  });
  expect(onDraftSave).toHaveBeenCalledExactlyOnceWith({
    answers,
    comment: "Latest",
  });
});

it.each(["Please reconsider.\nThank you.", "  "])(
  "submits notes alone verbatim (%j)",
  async (comment) => {
    const { root, click, typeComment, onSubmit } = renderSubmissionForm([
      regions,
      { ...regions, question: "Which other regions?" },
    ]);
    const submit = root.querySelector<HTMLButtonElement>(".ask-submit-btn")!;
    expect(submit.disabled).toBe(true);
    await typeComment(comment);
    expect(submit.disabled).toBe(false);
    await click("Submit");
    expect(onSubmit).toHaveBeenCalledExactlyOnceWith({
      answers: [{ selectedOptions: [] }, { selectedOptions: [] }],
      comment,
    });
  },
);

it("enables Submit when a snapshot restores notes alone", () => {
  const { root, render } = renderSubmissionForm([regions]);
  render({
    answers: [{ selectedOptions: [], other: false, customText: "" }],
    comment: "Restored",
  });
  expect(
    root.querySelector<HTMLTextAreaElement>(".ask-comment-input")?.value,
  ).toBe("Restored");
  expect(
    root.querySelector<HTMLButtonElement>(".ask-submit-btn")?.disabled,
  ).toBe(false);
});
