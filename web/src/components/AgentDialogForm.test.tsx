// @vitest-environment jsdom
import { act } from "preact/test-utils";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { AgentDialogMessage } from "../generated/protocol";
import { everyField } from "../test-support/agentFormFields";
import { ownedRoots } from "../test-support/preactAct";
import type { AgentDialogDraft, PendingAgentDialog } from "../types";
import { AgentDialogForm } from "./AgentDialogForm";
import { DevModeContext } from "../devMode";

const roots = ownedRoots();

function mountDialog(
  kind: AgentDialogMessage["kind"],
  options = ["Alpha", "Beta"],
) {
  const root = roots.create();
  const onResponse = vi.fn();
  const dialog: PendingAgentDialog = {
    draft: {},
    type: "agent_dialog",
    tid: 7,
    dialog_id: "dialog",
    kind,
    title: "Choose",
    options: kind === "select" ? options : undefined,
    placeholder: kind === "input" ? "Name" : undefined,
  };
  roots.render(
    <AgentDialogForm
      dialog={dialog}
      disabled={false}
      onResponse={onResponse}
      onDraftEdit={vi.fn()}
      onDraftSave={vi.fn()}
      onCancelTimeout={vi.fn()}
    />,
    root,
  );
  return { root, onResponse };
}

function click(root: HTMLElement, label: string) {
  const button = Array.from(root.querySelectorAll("button")).find(
    (button) => button.textContent === label,
  );
  expect(button).toBeDefined();
  void act(() => {
    button!.click();
  });
}

it("offers the exact options and submits the selected value", () => {
  const { root, onResponse } = mountDialog("select");
  expect(
    Array.from(root.querySelectorAll("button"), (button) => button.textContent),
  ).toEqual(["Alpha", "Beta", "Dismiss", "Submit"]);
  expect(root.querySelector("textarea, input")).toBeNull();
  click(root, "Beta");
  click(root, "Submit");
  expect(onResponse).toHaveBeenCalledExactlyOnceWith({
    type: "agent_dialog_response",
    tid: 7,
    dialog_id: "dialog",
    outcome: "value",
    value: "Beta",
  });
});

it.each([
  ["No", "declined"],
  ["Yes", "confirmed"],
  ["Dismiss", "cancelled"],
])("sends the distinct result for %s", (label, outcome) => {
  const { root, onResponse } = mountDialog("confirm");
  click(root, label);
  expect(onResponse).toHaveBeenCalledExactlyOnceWith({
    type: "agent_dialog_response",
    tid: 7,
    dialog_id: "dialog",
    outcome,
  });
});

it("shows the supplied placeholder and submits empty input", () => {
  const { root, onResponse } = mountDialog("input");
  expect(root.querySelector("input")?.placeholder).toBe("Name");
  click(root, "Submit");
  expect(onResponse).toHaveBeenCalledExactlyOnceWith({
    type: "agent_dialog_response",
    tid: 7,
    dialog_id: "dialog",
    outcome: "value",
    value: "",
  });
});

it.each(["a b", "a  b", "a\tb", ""])("submits option %j verbatim", (value) => {
  const options = ["a b", "a  b", "a\tb", ""];
  const { root, onResponse } = mountDialog("select", options);
  expect(
    Array.from(
      root.querySelectorAll(".ask-option-label"),
      (label) => label.textContent,
    ),
  ).toEqual(["a b", "a  b", "a\tb", "(empty string)"]);
  click(root, value === "" ? "(empty string)" : value);
  click(root, "Submit");
  expect(onResponse).toHaveBeenCalledExactlyOnceWith({
    type: "agent_dialog_response",
    tid: 7,
    dialog_id: "dialog",
    outcome: "value",
    value,
  });
});

function mountElicitation(
  dialog: Partial<PendingAgentDialog> & Pick<PendingAgentDialog, "kind">,
) {
  const root = roots.create();
  const onResponse = vi.fn();
  const onCancelTimeout = vi.fn();
  const onDraftEdit = vi.fn();
  const onDraftSave = vi.fn();
  const render = (changes: Partial<PendingAgentDialog> = {}) => {
    roots.render(
      <AgentDialogForm
        dialog={{
          type: "agent_dialog",
          tid: 7,
          dialog_id: "dialog",
          title: "",
          server: "fx",
          message: "Please answer",
          can_decline: true,
          draft: {},
          ...dialog,
          ...changes,
        }}
        disabled={false}
        onResponse={onResponse}
        onDraftEdit={onDraftEdit}
        onDraftSave={onDraftSave}
        onCancelTimeout={onCancelTimeout}
      />,
      root,
    );
  };
  render();
  return {
    root,
    onResponse,
    onCancelTimeout,
    onDraftEdit,
    onDraftSave,
    render,
  };
}

const buttons = (root: HTMLElement) =>
  Array.from(root.querySelectorAll(".ask-submit-row button"), (button) => ({
    text: button.textContent,
    disabled: (button as HTMLButtonElement).disabled,
  }));

const control = (root: HTMLElement, label: string) =>
  root.querySelector<HTMLInputElement>(`input[aria-label="${label}"]`)!;

function type(root: HTMLElement, label: string, value: string) {
  const input = control(root, label);
  void act(() => {
    input.value = value;
    input.dispatchEvent(new Event("input", { bubbles: true }));
  });
}

const pressed = (root: HTMLElement) =>
  Array.from(
    root.querySelectorAll('button[aria-pressed="true"]'),
    (button) => button.textContent,
  );

const alerts = (root: HTMLElement) =>
  Array.from(
    root.querySelectorAll('[role="alert"]'),
    (alert) => alert.textContent,
  );

it("renders a control for every field type, prefilled with its default", () => {
  const { root } = mountElicitation({ kind: "form", fields: everyField });
  expect(
    Array.from(root.querySelectorAll("input"), (input) => [
      input.getAttribute("aria-label"),
      input.type,
      input.type === "checkbox" ? input.checked : input.value,
    ]),
  ).toEqual([
    ["1", "text", ""],
    ["Str", "text", "abc"],
    ["email", "email", ""],
    ["uri", "url", ""],
    ["date", "date", ""],
    ["dt", "datetime-local", ""],
    ["num", "number", "1.5"],
    ["int", "number", "3"],
    [null, "checkbox", true],
    ["afirst", "text", ""],
  ]);
  expect(control(root, "int").step).toBe("1");
  expect(control(root, "num").step).toBe("any");
  expect(
    Array.from(
      root.querySelectorAll(".ask-options-interactive button"),
      (button) => button.textContent,
    ),
  ).toEqual("r g Red Green Red Green a b c Aye Bee".split(" "));
  expect(pressed(root)).toEqual(["g", "Red", "a", "Bee"]);
  expect(root.textContent).toContain("A string");
  expect(root.querySelector("label.search-option")?.textContent).toBe("bool");
  expect(buttons(root).map((button) => button.text)).toEqual([
    "Dismiss",
    "Decline",
    "Submit",
  ]);
});

it("submits what every control holds", () => {
  const { root, onResponse } = mountElicitation({
    kind: "form",
    fields: everyField,
  });
  type(root, "1", "one");
  type(root, "Str", "hello");
  type(root, "email", "a@example.com");
  type(root, "uri", "https://example.com");
  type(root, "date", "2026-01-02");
  type(root, "num", "2.25");
  type(root, "int", "2");
  void act(() => {
    root.querySelector<HTMLInputElement>('input[type="checkbox"]')!.click();
  });
  click(root, "r");
  click(root, "Aye");
  click(root, "b");
  click(root, "Submit");
  expect(onResponse).toHaveBeenCalledExactlyOnceWith({
    type: "agent_dialog_response",
    tid: 7,
    dialog_id: "dialog",
    outcome: "submitted",
    content: {
      "1": "one",
      zstr: "hello",
      email: "a@example.com",
      uri: "https://example.com",
      date: "2026-01-02",
      num: 2.25,
      int: 2,
      bool: false,
      enum1: "r",
      oneOf: "r",
      multi: ["a", "b"],
      multiT: ["a", "b"],
    },
  });
});

it("deselects an optional single choice but not a required one", () => {
  const options = [{ value: "a", label: "Alpha" }];
  const { root } = mountElicitation({
    kind: "form",
    fields: [
      { key: "o", type: "choice", label: "Optional", options },
      {
        key: "r",
        type: "choice",
        label: "Required",
        required: true,
        options: [{ value: "b", label: "Beta" }],
      },
    ],
  });
  click(root, "Alpha");
  click(root, "Beta");
  expect(pressed(root)).toEqual(["Alpha", "Beta"]);
  click(root, "Alpha");
  click(root, "Beta");
  expect(pressed(root)).toEqual(["Beta"]);
});

it("shows errors under the fields after Submit and sends nothing", () => {
  const { root, onResponse } = mountElicitation({
    kind: "form",
    fields: everyField,
  });
  type(root, "Str", "a");
  type(root, "int", "");
  expect(alerts(root)).toEqual([]);
  click(root, "Submit");
  expect(alerts(root)).toEqual(["At least 2 characters", "Required"]);
  expect(control(root, "Str").getAttribute("aria-invalid")).toBe("true");
  expect(onResponse).not.toHaveBeenCalled();
  expect(document.activeElement).toBe(control(root, "Str"));

  type(root, "Str", "ab");
  type(root, "int", "1");
  expect(alerts(root)).toEqual([]);
  click(root, "Submit");
  expect(onResponse).toHaveBeenCalledOnce();
});

it("offers only buttons for a form without fields", () => {
  const { root, onResponse } = mountElicitation({ kind: "form" });
  expect(root.querySelector("input")).toBeNull();
  click(root, "Submit");
  expect(onResponse).toHaveBeenCalledExactlyOnceWith(
    expect.objectContaining({ outcome: "submitted", content: {} }),
  );
});

it.each([
  ["Decline", "declined"],
  ["Dismiss", "cancelled"],
])("sends %s without content", (label, outcome) => {
  const { root, onResponse } = mountElicitation({
    kind: "form",
    fields: everyField,
  });
  click(root, label);
  expect(onResponse).toHaveBeenCalledExactlyOnceWith({
    type: "agent_dialog_response",
    tid: 7,
    dialog_id: "dialog",
    outcome,
  });
});

it("hides Decline when the dialog cannot be declined", () => {
  const { root } = mountElicitation({ kind: "form", can_decline: false });
  expect(buttons(root).map((button) => button.text)).toEqual([
    "Dismiss",
    "Submit",
  ]);
});

it("shows a link's host and full URL, and answers Continue", () => {
  const url = "https://bank.com@evil.example/login?next=1";
  const { root, onResponse } = mountElicitation({ kind: "url", url });
  expect(root.querySelector(".ask-option-label")?.textContent).toBe(
    "evil.example",
  );
  expect(root.querySelector(".ask-option-desc")?.textContent).toBe(url);
  const link = root.querySelector("a")!;
  expect(link.textContent).toBe("Open link");
  expect(link.getAttribute("href")).toBe(url);
  expect(link.target).toBe("_blank");
  expect(link.rel).toBe("noopener noreferrer");
  click(root, "Continue");
  expect(onResponse).toHaveBeenCalledExactlyOnceWith({
    type: "agent_dialog_response",
    tid: 7,
    dialog_id: "dialog",
    outcome: "confirmed",
  });
});

it("counts down to the deadline and stops on request or on an edit", () => {
  vi.useFakeTimers({ now: 1_000_000 });
  try {
    const { root, onCancelTimeout } = mountElicitation({
      kind: "form",
      fields: everyField,
      deadline_ms: 1_000_000 + 65_000,
    });
    const timer = () =>
      root.querySelector(".permission-prompt-timeout")?.textContent;
    expect(timer()).toBe("Cancelled automatically in 1:05");
    void act(() => {
      vi.advanceTimersByTime(6000);
    });
    expect(timer()).toBe("Cancelled automatically in 0:59");

    void act(() => {
      root
        .querySelector<HTMLButtonElement>(
          'button[aria-label="Stop the countdown and wait for your answer"]',
        )!
        .click();
    });
    expect(onCancelTimeout).toHaveBeenLastCalledWith(7, "dialog");
    type(root, "1", "x");
    expect(onCancelTimeout).toHaveBeenCalledTimes(2);
  } finally {
    vi.useRealTimers();
  }
});

it("shows no countdown without a deadline, and edits cancel nothing", () => {
  const { root, onCancelTimeout } = mountElicitation({
    kind: "form",
    fields: everyField,
  });
  expect(root.querySelector(".permission-prompt-timer")).toBeNull();
  type(root, "1", "x");
  expect(onCancelTimeout).not.toHaveBeenCalled();
});

it.each([
  ["form", "submitted", ["Dismiss", "Decline", "Sending…"]],
  ["form", "declined", ["Dismiss", "Sending…", "Submit"]],
  ["form", "cancelled", ["Sending…", "Decline", "Submit"]],
  ["url", "confirmed", ["Dismiss", "Decline", "Sending…"]],
] as const)("is disabled while a %s sends %s", (kind, sending, labels) => {
  const { root } = mountElicitation({
    kind,
    url: kind === "url" ? "https://example.com" : undefined,
    fields: kind === "form" ? everyField : undefined,
    deadline_ms: Date.now() + 60_000,
    sending,
  });
  expect(buttons(root)).toEqual(
    labels.map((text) => ({ text, disabled: true })),
  );
  expect(
    Array.from(
      root.querySelectorAll("input, button:not(.markdown-toggle-btn)"),
      (element) => element.matches(":disabled"),
    ),
  ).not.toContain(false);
});

it("shows a refusal and keeps the answers for another try", () => {
  const { root, render } = mountElicitation({
    kind: "form",
    fields: everyField,
  });
  type(root, "1", "taken");
  click(root, "r");
  render({ sending: "submitted" });
  render({ error: "Name is taken" });
  expect(alerts(root)).toEqual(["Name is taken"]);
  expect(control(root, "1").value).toBe("taken");
  expect(pressed(root)).toContain("r");
  expect(buttons(root).map((button) => button.disabled)).toEqual([
    false,
    false,
    false,
  ]);
});

it.each([
  ["a link", { kind: "url", url: "https://example.com/a" }, "confirmed"],
  ["a valid form", { kind: "form", fields: everyField }, "submitted"],
] as const)(
  "answers %s from no control but its own buttons",
  (_name, request, sent) => {
    vi.stubGlobal("navigator", {
      clipboard: { writeText: () => Promise.resolve() },
    });
    for (const sending of [undefined, sent]) {
      const root = roots.create();
      const onResponse = vi.fn();
      roots.render(
        <DevModeContext.Provider value={true}>
          <AgentDialogForm
            dialog={{
              type: "agent_dialog",
              tid: 7,
              dialog_id: "dialog",
              title: "",
              server: "fx",
              message: "```\ncode\n```",
              can_decline: true,
              source_seq: 1,
              sending,
              draft: {},
              ...request,
            }}
            disabled={false}
            onResponse={onResponse}
            onDraftEdit={vi.fn()}
            onDraftSave={vi.fn()}
            onCancelTimeout={vi.fn()}
          />
        </DevModeContext.Provider>,
        root,
      );
      const press = (selector: string) => {
        const elements = root.querySelectorAll<HTMLElement>(selector);
        expect(elements.length, selector).toBeGreaterThan(0);
        for (const element of elements)
          void act(() => {
            element.click();
          });
      };
      press(".view-source-btn");
      press(".source-event-header");
      press(".tabs button:last-child");
      press(".btn-copy");
      press(".tabs button:first-child");
      press(".btn-copy");
      press(".markdown-toggle-btn");
      press(".btn-copy");
      expect(onResponse).not.toHaveBeenCalled();
      expect(
        Array.from(
          root.querySelectorAll('button:not([type="button"])'),
          (button) => button.className,
        ),
      ).toEqual(["ask-submit-btn"]);
    }
  },
);

it.each(["choice", "choices"] as const)(
  "names an empty %s option that has no label",
  (type) => {
    const options = [
      { value: "", label: "" },
      { value: "a", label: "A" },
    ];
    const { root, onResponse } = mountElicitation({
      kind: "form",
      fields: [{ key: "c", type, label: "Pick", options }],
    });
    expect(
      Array.from(
        root.querySelectorAll(".ask-option-label"),
        (label) => label.textContent,
      ),
    ).toEqual(["(empty string)", "A"]);
    click(root, "(empty string)");
    click(root, "Submit");
    expect(onResponse).toHaveBeenCalledExactlyOnceWith(
      expect.objectContaining({
        content: { c: type === "choice" ? "" : [""] },
      }),
    );
  },
);

const draft = {
  "1": "drafted",
  int: "",
  bool: false,
  enum1: null,
  multi: ["b", "c"],
};

const checked = (root: HTMLElement) =>
  root.querySelector<HTMLInputElement>('input[type="checkbox"]')!.checked;

function expectDraftShown(root: HTMLElement) {
  expect(control(root, "1").value).toBe("drafted");
  expect(control(root, "int").value).toBe("");
  // Not in the draft, so still the default.
  expect(control(root, "Str").value).toBe("abc");
  expect(checked(root)).toBe(false);
  expect(pressed(root)).toEqual(["Red", "b", "c", "Bee"]);
}

it("restores what a draft holds", () => {
  const { root } = mountElicitation({
    kind: "form",
    fields: everyField,
    draft,
  });
  expectDraftShown(root);
});

it("shows a draft arriving from elsewhere without reporting an edit", () => {
  const { root, render, onDraftEdit, onDraftSave, onCancelTimeout } =
    mountElicitation({
      kind: "form",
      fields: everyField,
      deadline_ms: Date.now() + 60_000,
    });
  render({ draft });
  expectDraftShown(root);
  expect(onDraftEdit).not.toHaveBeenCalled();
  expect(onDraftSave).not.toHaveBeenCalled();
  expect(onCancelTimeout).not.toHaveBeenCalled();
});

it("stays disabled when a draft arrives while sending", () => {
  const { root, render } = mountElicitation({
    kind: "form",
    fields: everyField,
    sending: "submitted",
  });
  render({ draft });
  expectDraftShown(root);
  expect(
    Array.from(
      root.querySelectorAll("input, button:not(.markdown-toggle-btn)"),
      (element) => element.matches(":disabled"),
    ),
  ).not.toContain(false);
});

it("keeps typed contents when an answer is refused", () => {
  const { root, render, onDraftEdit } = mountElicitation({
    kind: "form",
    fields: everyField,
  });
  type(root, "1", "taken");
  render({ draft: { "1": "taken" }, sending: "submitted" });
  render({ draft: { "1": "taken" }, error: "Name is taken" });
  expect(alerts(root)).toEqual(["Name is taken"]);
  expect(control(root, "1").value).toBe("taken");
  expect(onDraftEdit).toHaveBeenCalledOnce();
});

it("does not overwrite unreadable input with its own draft", () => {
  const { root, render, onDraftEdit } = mountElicitation({
    kind: "form",
    fields: everyField,
  });
  // jsdom cannot hold partial number text, so report it as the browser does.
  const input = control(root, "int");
  Object.defineProperty(input, "validity", { value: { badInput: true } });
  const write = vi.spyOn(input, "value", "set");
  void act(() => {
    input.dispatchEvent(new Event("input", { bubbles: true }));
  });
  expect(onDraftEdit).toHaveBeenLastCalledWith({ int: "" });
  render({ draft: { int: "" } });
  expect(write).not.toHaveBeenCalled();
  click(root, "Submit");
  expect(alerts(root)).toEqual(["Enter a whole number"]);
});

it("asks every input what it cannot read when submitting", () => {
  const { root, onResponse } = mountElicitation({
    kind: "form",
    fields: everyField,
  });
  // jsdom reports no partial text: as for a half-typed date in an empty field,
  // no input event announces it.
  const input = control(root, "int");
  const validity = { badInput: true };
  Object.defineProperty(input, "validity", { value: validity });
  click(root, "Submit");
  expect(alerts(root)).toEqual(["Enter a whole number"]);
  expect(onResponse).not.toHaveBeenCalled();

  validity.badInput = false;
  void act(() => {
    input.dispatchEvent(new KeyboardEvent("keyup", { bubbles: true }));
  });
  expect(alerts(root)).toEqual([]);
});

it("drafts every edited field on top of the current draft", () => {
  const { root, render, onDraftEdit } = mountElicitation({
    kind: "form",
    fields: everyField,
  });
  type(root, "Str", "hello");
  expect(onDraftEdit).toHaveBeenLastCalledWith({ zstr: "hello" });
  render({ draft: { zstr: "hello" } });
  click(root, "g");
  expect(onDraftEdit).toHaveBeenLastCalledWith({ zstr: "hello", enum1: null });
});

describe("saving a draft", () => {
  beforeEach(() => {
    vi.useFakeTimers();
  });
  afterEach(() => {
    vi.useRealTimers();
  });

  // The owner of the form hands each edited draft back to it.
  const mountOwned = () => {
    const form = mountElicitation({ kind: "form", fields: everyField });
    form.onDraftEdit.mockImplementation((draft: AgentDialogDraft) => {
      form.render({ draft });
    });
    return form;
  };

  it("waits for typing to pause", () => {
    const { root, onDraftSave } = mountOwned();
    type(root, "1", "a");
    void act(() => {
      vi.advanceTimersByTime(499);
    });
    type(root, "1", "ab");
    void act(() => {
      vi.advanceTimersByTime(499);
    });
    expect(onDraftSave).not.toHaveBeenCalled();
    void act(() => {
      vi.advanceTimersByTime(1);
    });
    expect(onDraftSave).toHaveBeenCalledExactlyOnceWith({ "1": "ab" });
  });

  it.each(["r", "a"])("saves a click on %s at once", (label) => {
    const { root, onDraftSave } = mountOwned();
    click(root, label);
    expect(onDraftSave).toHaveBeenCalledOnce();
  });

  it("saves a checkbox at once", () => {
    const { root, onDraftSave } = mountOwned();
    void act(() => {
      root.querySelector<HTMLInputElement>('input[type="checkbox"]')!.click();
    });
    expect(onDraftSave).toHaveBeenCalledExactlyOnceWith({ bool: false });
  });

  it("saves typed text before sending an answer", () => {
    const { root, onDraftSave, onResponse } = mountOwned();
    type(root, "1", "a");
    click(root, "Dismiss");
    expect(onDraftSave).toHaveBeenCalledExactlyOnceWith({ "1": "a" });
    expect(onDraftSave.mock.invocationCallOrder[0]).toBeLessThan(
      onResponse.mock.invocationCallOrder[0]!,
    );
  });

  it("drops a queued save once a draft from elsewhere replaces it", () => {
    const { root, render, onDraftSave } = mountOwned();
    type(root, "1", "a");
    render({ draft: { "1": "theirs" } });
    void act(() => {
      vi.advanceTimersByTime(500);
    });
    expect(onDraftSave).not.toHaveBeenCalled();
  });
});
