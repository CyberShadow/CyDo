/** @vitest-environment jsdom */

import { act } from "preact/test-utils";
import {
  afterAll,
  afterEach,
  beforeAll,
  describe,
  expect,
  it,
  onTestFinished,
  vi,
} from "vitest";
import type { ConversationOutlineEntry } from "../conversationOutline";
import { closeSnapshots, snapshot } from "../headless/snapshot";
import { OverlayProvider } from "../overlay";
import { ownedRoots } from "../test-support/preactAct";
import { ConversationOutline } from "./ConversationOutline";

afterEach(async () => {
  await closeSnapshots();
});

const entries: ConversationOutlineEntry[] = [
  {
    key: "prompt",
    origin: 1,
    originKind: "user",
    messageKey: "prompt",
    kind: "user",
    preview: "Question",
    final: false,
  },
  {
    key: "text-1",
    origin: 2,
    originKind: "agent",
    messageKey: "reply",
    kind: "agent",
    preview: "Working",
    final: false,
  },
  {
    key: "text-2",
    origin: 3,
    originKind: "agent",
    messageKey: "reply",
    kind: "agent",
    preview: "Answer",
    final: true,
  },
];

describe("ConversationOutline", () => {
  const roots = ownedRoots();

  it("styles prompt, intermediate and final entries without adding role labels", () => {
    const root = roots.create();
    roots.render(
      <ConversationOutline
        entries={entries}
        onSelect={vi.fn()}
        onClose={vi.fn()}
        mobile={false}
        transcript={{ current: null }}
      />,
      root,
    );
    const rows = [...root.querySelectorAll("li:not(.overview-position)")];
    expect(rows.map((row) => row.className)).toEqual([
      "overview-user",
      "overview-intermediate",
      "overview-final",
    ]);
    expect(rows.map((row) => row.querySelector("button")?.className)).toEqual([
      "user-message",
      "assistant-message",
      "assistant-message",
    ]);
    expect(rows.map((row) => row.textContent)).toEqual([
      "Question",
      "Working",
      "Answer",
    ]);
  });

  it.each(["steering", "synthetic"] as const)(
    "styles the %s badge and includes it in the button name",
    (label) => {
      const root = roots.create();
      roots.render(
        <ConversationOutline
          entries={[{ ...entries[0]!, badge: { label, class: label } }]}
          onSelect={vi.fn()}
          onClose={vi.fn()}
          mobile={false}
          transcript={{ current: null }}
        />,
        root,
      );
      const button = root.querySelector<HTMLButtonElement>("ol button")!;
      const badge = button.querySelector(".meta-badge");
      expect(badge?.classList.contains(label)).toBe(true);
      expect(badge?.textContent).toBe(label);
      expect(button.getAttribute("aria-label")).toBe(`${label} Question`);
      expect(button.title).toBe("Question");
    },
  );

  it("shows a named CyDo icon and includes its label in the row tooltip", () => {
    const root = roots.create();
    roots.render(
      <ConversationOutline
        entries={[
          {
            ...entries[0]!,
            cydoLabel: "Task result",
            cydoLabelIsPreview: false,
            preview: "Checks passed",
          },
        ]}
        onSelect={vi.fn()}
        onClose={vi.fn()}
        mobile={false}
        transcript={{ current: null }}
      />,
      root,
    );
    const button = root.querySelector<HTMLButtonElement>("ol button")!;
    const icon = button.querySelector('[role="img"]');
    expect(icon?.getAttribute("aria-label")).toBe("Task result");
    expect(icon?.querySelector("svg")).toBeTruthy();
    expect(button.title).toBe("Task result: Checks passed");
    expect(button.textContent.trim()).toBe("Checks passed");
    expect(button.querySelector(".meta-badge")).toBeNull();
  });

  it("uses the original CyDo label once when it supplies the preview", () => {
    const root = roots.create();
    const label = "Task   result";
    roots.render(
      <ConversationOutline
        entries={[
          {
            ...entries[0]!,
            cydoLabel: label,
            cydoLabelIsPreview: true,
            preview: "Task result",
          },
        ]}
        onSelect={vi.fn()}
        onClose={vi.fn()}
        mobile={false}
        transcript={{ current: null }}
      />,
      root,
    );
    const button = root.querySelector<HTMLButtonElement>("ol button")!;
    expect(button.getAttribute("aria-label")).toBe(label);
    expect(button.title).toBe(label);
    expect(button.textContent.trim()).toBe("Task result");
    expect(button.querySelector('[aria-hidden="true"] svg')).toBeTruthy();
  });

  it.each([false, true])(
    "keeps the named question icon when final is %s",
    async (final) => {
      const root = roots.create();
      const onSelect = vi.fn();
      const question: ConversationOutlineEntry = {
        key: "ask",
        origin: 4,
        originKind: "question",
        messageKey: "reply",
        blockKey: "ask",
        kind: "agent",
        questionCount: 2,
        preview: "Which regions?",
        final,
      };
      const answer: ConversationOutlineEntry = {
        key: "ask:answer",
        origin: 4,
        originKind: "answer",
        messageKey: "reply",
        blockKey: "ask",
        kind: "user",
        preview: "East, Central · Weekly",
        final: false,
      };
      roots.render(
        <ConversationOutline
          entries={[question, answer]}
          onSelect={onSelect}
          onClose={vi.fn()}
          mobile={false}
          transcript={{ current: null }}
        />,
        root,
      );

      const [questionButton, answerButton] =
        root.querySelectorAll<HTMLButtonElement>("ol button");
      expect(questionButton!.parentElement?.className).toBe(
        final ? "overview-final" : "overview-intermediate",
      );
      expect(questionButton!.className).toBe("assistant-message");
      expect(
        questionButton!.querySelector(".overview-preview")?.textContent,
      ).toBe(question.preview);
      expect(
        questionButton!
          .querySelector(".overview-question-count")
          ?.textContent.trim(),
      ).toBe("(+1)");
      expect(questionButton!.title).toBe("Which regions? (+1)");
      const { document, injected } = snapshot(root.innerHTML);
      // Happy DOM does not supply the browser default for visibility.
      document.body.style.visibility = "visible";
      const button = document.querySelector("ol button")!;
      const accessibleName = await injected.expect(
        button,
        {
          expression: "to.have.accessible.name",
          expectedText: [
            { regexSource: /^Question ?Which regions\? \(\+1\)$/.source },
          ],
        },
        [button],
      );
      expect(accessibleName).toMatchObject({ matches: true });
      const icons = questionButton!.querySelectorAll(
        '[role="img"][aria-label="Question"][title="Question"]',
      );
      expect(icons).toHaveLength(1);
      expect(icons[0]!.querySelector("svg")).toBeTruthy();

      expect(answerButton!.className).toBe("user-message");
      expect(answerButton!.textContent).toBe(answer.preview);
      expect(answerButton!.querySelector('[role="img"]')).toBeNull();
      await act(() => {
        questionButton!.click();
        answerButton!.click();
      });
      expect(onSelect.mock.calls).toEqual([[question], [answer]]);
    },
  );

  it("describes empty previews", () => {
    const root = roots.create();
    roots.render(
      <ConversationOutline
        entries={[{ ...entries[0]!, badge: undefined, preview: "" }]}
        onSelect={vi.fn()}
        onClose={vi.fn()}
        mobile={false}
        transcript={{ current: null }}
      />,
      root,
    );
    const button = root.querySelector("ol button")!;
    expect(button.querySelector("em")?.textContent).toBe("(no text)");
    expect(button.getAttribute("aria-label")).toBe("(no text)");
    expect(button.getAttribute("title")).toBe("(no text)");
  });

  it("disables only unloaded entries while history is busy", async () => {
    const root = roots.create();
    const onSelect = vi.fn();
    const unloaded = { ...entries[0]!, messageKey: undefined };
    const loaded = entries[1]!;
    const render = (historyBusy: boolean) => {
      roots.render(
        <ConversationOutline
          entries={[unloaded, loaded]}
          historyBusy={historyBusy}
          onSelect={onSelect}
          onClose={vi.fn()}
          mobile={false}
          transcript={{ current: null }}
        />,
        root,
      );
    };
    const buttons = () => root.querySelectorAll<HTMLButtonElement>("ol button");

    render(true);
    expect([...buttons()].map((button) => button.disabled)).toEqual([
      true,
      false,
    ]);
    await act(() => {
      buttons()[0]!.click();
      buttons()[1]!.click();
    });
    expect(onSelect).toHaveBeenCalledExactlyOnceWith(loaded);

    onSelect.mockClear();
    render(false);
    expect(buttons()[0]!.disabled).toBe(false);
    await act(() => {
      buttons()[0]!.click();
    });
    expect(onSelect).toHaveBeenCalledExactlyOnceWith(unloaded);
  });

  it("hides the bracket when the transcript gives way to the welcome screen", () => {
    const messages = document.createElement("div");
    messages.innerHTML = `<div class="message-list-inner"><div data-outline-key="prompt"></div></div>`;
    const transcript: { current: HTMLElement | null } = { current: messages };
    const root = roots.create();
    const render = (shown: ConversationOutlineEntry[]) => {
      roots.render(
        <ConversationOutline
          entries={shown}
          onSelect={vi.fn()}
          onClose={vi.fn()}
          mobile={false}
          transcript={transcript}
        />,
        root,
      );
    };
    const bracket = () =>
      root.querySelector<HTMLLIElement>(".overview-position")!;

    render(entries.slice(0, 1));
    expect(bracket().hidden).toBe(false);

    // Undoing the first message leaves no entries and no transcript.
    transcript.current = null;
    render([]);
    expect(bracket().hidden).toBe(true);
  });

  describe("following the transcript", () => {
    // jsdom lays nothing out: the last entry starts far below a 100px list.
    const layout = {
      offsetTop: (element: Element) =>
        [...element.parentElement!.children].indexOf(element) * 200,
      offsetHeight: () => 25,
      clientHeight: () => 100,
      scrollHeight: () => 1000,
    };
    beforeAll(() => {
      for (const [name, get] of Object.entries(layout))
        Object.defineProperty(HTMLElement.prototype, name, {
          configurable: true,
          get() {
            return get(this as Element);
          },
        });
    });
    afterAll(() => {
      for (const name of Object.keys(layout))
        Reflect.deleteProperty(HTMLElement.prototype, name);
    });

    const messages = document.createElement("div");
    messages.innerHTML = `<div class="message-list-inner"><div data-outline-key="reply"></div></div>`;
    const mount = () => {
      const root = roots.create();
      const render = (
        props: Partial<{
          entries: ConversationOutlineEntry[];
          historyBusy: boolean;
          mobile: boolean;
        }> = {},
      ) => {
        roots.render(
          <OverlayProvider>
            <ConversationOutline
              entries={[...entries]}
              onSelect={vi.fn()}
              onClose={vi.fn()}
              mobile={false}
              transcript={{ current: messages }}
              {...props}
            />
          </OverlayProvider>,
          root,
        );
      };
      const list = () => root.querySelector("ol")!;
      return { render, list };
    };
    // An update runs in a task after the next frame.
    const updated = () =>
      new Promise((resolve) =>
        requestAnimationFrame(() => setTimeout(resolve)),
      );

    it("scrolls to the bracket after an update", async () => {
      const { render, list } = mount();
      render();
      list().scrollTop = 0;
      render();
      await updated();
      expect(list().scrollTop).toBeGreaterThan(0);
    });

    it("stays held when history loads across a breakpoint change", async () => {
      // The shared stand-in requires an autofocus control, which only the
      // browser does without.
      const showModal = vi
        .spyOn(HTMLDialogElement.prototype, "showModal")
        .mockImplementation(function (this: HTMLDialogElement) {
          this.open = true;
        });
      onTestFinished(() => {
        showModal.mockRestore();
      });
      const { render, list } = mount();
      render({ historyBusy: true });
      render({ historyBusy: true, mobile: true });
      list().scrollTop = 0;
      render({ mobile: true });
      await updated();
      expect(list().scrollTop).toBe(0);
    });

    it("stays put under the pointer while the transcript is replaced", async () => {
      const { render, list } = mount();
      render();
      await act(() => {
        list().dispatchEvent(new Event("pointerenter"));
      });
      render({ entries: [] });
      render();
      list().scrollTop = 0;
      render();
      await updated();
      expect(list().scrollTop).toBe(0);
    });
  });
});
