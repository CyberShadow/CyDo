// @vitest-environment jsdom
import { createRef } from "preact";
import { useState } from "preact/hooks";
import { act } from "preact/test-utils";
import { afterEach, expect, it, vi } from "vitest";
import type { AskUserQuestionDraftAnswer, AskQuestion } from "../protocol";
import { ownedRoots } from "../test-support/preactAct";
import { AskUserForm } from "./AskUserForm";
import { LocalFileContext } from "./LocalFileContext";

const roots = ownedRoots();
type AskUserFormProps = Parameters<typeof AskUserForm>[0];

function ControlledAskUserForm(
  props: Omit<AskUserFormProps, "draft" | "onDraftEdit" | "onDraftSave"> & {
    onDraftSave?: AskUserFormProps["onDraftSave"];
    snapshot?: AskUserQuestionDraftAnswer[];
  },
) {
  const [draft, setDraft] = useState<AskUserQuestionDraftAnswer[]>(() =>
    props.questions.map(() => ({
      selectedOptions: [],
      other: false,
      customText: "",
    })),
  );
  return (
    <AskUserForm
      {...props}
      draft={props.snapshot ?? draft}
      onDraftEdit={setDraft}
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

function renderQuoteForm() {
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
    />,
    root,
  );
  const others = root.querySelectorAll<HTMLButtonElement>("button.other");
  const inputs = () => root.querySelectorAll<HTMLTextAreaElement>("textarea");
  return { root, insertTextRef, onSubmit, others, inputs };
}

it("exposes an inserter only while an Other answer is open", async () => {
  const { insertTextRef, others, inputs } = renderQuoteForm();
  expect(insertTextRef.current).toBeNull();

  await act(() => {
    others[0]!.click();
  });
  expect(insertTextRef.current).toBeTypeOf("function");
  expect(document.activeElement).toBe(inputs()[0]);

  await act(() => {
    others[0]!.click();
  });
  expect(insertTextRef.current).toBeNull();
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
      [
        { selectedOptions: [] },
        { selectedOptions: [], customText: "Existing text\n\n> quote\n\n" },
      ],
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
  const root = roots.create();
  const onSubmit = vi.fn();
  const render = (snapshot?: AskUserQuestionDraftAnswer[]) => {
    roots.render(
      <ControlledAskUserForm
        questions={questions}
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
  const typeOther = (value: string) =>
    act(() => {
      const input = root.querySelector("textarea")!;
      input.value = value;
      input.dispatchEvent(new Event("input", { bubbles: true }));
    });
  return { root, click, typeOther, onSubmit, onDraftSave, render };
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
      [
        {
          selectedOptions: ["East, Central", 'Quote "this". Done'],
          customText: 'a ". b\n- x',
        },
      ],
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
    [[{ selectedOptions: ["Same"] }]],
  ]);
});

it("omits custom text when a single-select option replaces Other", async () => {
  const { click, typeOther, onSubmit } = renderSubmissionForm([regions]);
  await click("Other");
  await typeOther("Discard this");
  await click("West");
  await click("Submit");

  expect(onSubmit.mock.calls).toStrictEqual([
    [[{ selectedOptions: ["West"] }]],
  ]);
});

it("clears a single-select option when Other is chosen", async () => {
  const { click, typeOther, onSubmit } = renderSubmissionForm([regions]);
  await click("West");
  await click("Other");
  await typeOther("Elsewhere");
  await click("Submit");

  expect(onSubmit.mock.calls).toStrictEqual([
    [[{ selectedOptions: [], customText: "Elsewhere" }]],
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
    [[{ selectedOptions: [] }, { selectedOptions: ["Tomorrow"] }]],
  ]);
});

it("renders an open Other answer and selected option from the draft", () => {
  const root = roots.create();
  roots.render(
    <AskUserForm
      questions={[{ ...regions, multiSelect: true }]}
      draft={[
        {
          selectedOptions: ["East, Central"],
          other: true,
          customText: "Remote",
        },
      ]}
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
  expect(root.querySelector("textarea")?.value).toBe("Remote");
  expect(
    root.querySelector<HTMLButtonElement>(".ask-submit-btn")?.disabled,
  ).toBe(false);
});

it("saves each option click immediately in question option order", async () => {
  const { click, onDraftSave } = renderSubmissionForm([
    { ...regions, multiSelect: true },
  ]);
  await click('Quote "this". Done');
  expect(onDraftSave).toHaveBeenNthCalledWith(1, [
    { selectedOptions: ['Quote "this". Done'], other: false, customText: "" },
  ]);
  await click("West");
  expect(onDraftSave).toHaveBeenNthCalledWith(2, [
    {
      selectedOptions: ["West", 'Quote "this". Done'],
      other: false,
      customText: "",
    },
  ]);
  expect(onDraftSave).toHaveBeenCalledTimes(2);
});

it("saves single-select option clicks with Other closed and its text retained", async () => {
  const { click, typeOther, onDraftSave } = renderSubmissionForm([regions]);
  await click("Other");
  expect(onDraftSave).toHaveBeenCalledExactlyOnceWith([
    { selectedOptions: [], other: true, customText: "" },
  ]);
  await typeOther("Keep this for later");
  await click("West");
  expect(onDraftSave).toHaveBeenNthCalledWith(2, [
    {
      selectedOptions: ["West"],
      other: false,
      customText: "Keep this for later",
    },
  ]);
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
  expect(onDraftSave).toHaveBeenCalledExactlyOnceWith([
    { selectedOptions: [], other: true, customText: "Latest" },
  ]);
});

it("cancels the queued text save when a snapshot replaces the displayed draft", async () => {
  vi.useFakeTimers();
  const { root, click, typeOther, onDraftSave, render } = renderSubmissionForm([
    regions,
  ]);
  await click("Other");
  onDraftSave.mockClear();
  await typeOther("Superseded");
  expect(root.querySelector("textarea")?.value).toBe("Superseded");

  render([{ selectedOptions: [], other: true, customText: "Restored" }]);

  expect(root.querySelector("textarea")?.value).toBe("Restored");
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
  expect(onDraftSave).toHaveBeenCalledExactlyOnceWith([
    { selectedOptions: [], other: true, customText: "Pending" },
  ]);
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

  expect(onSubmit).toHaveBeenCalledExactlyOnceWith([
    { selectedOptions: [], customText: "Submit this" },
  ]);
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
        draft={[{ selectedOptions: [], other, customText: "Remote" }]}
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
    expect(root.querySelector("textarea")?.value).toBe("Remote");
    expect(document.activeElement).toBe(externalInput);
  } finally {
    externalInput.remove();
  }
});
