/** @vitest-environment jsdom */

import { act } from "preact/test-utils";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { ConversationOutlineEntry } from "../conversationOutline";
import { closeSnapshots, snapshot } from "../headless/snapshot";
import { ownedRoots } from "../test-support/preactAct";
import { ConversationOutline } from "./ConversationOutline";

beforeEach(() => {
  vi.stubGlobal("matchMedia", () => ({
    matches: false,
    addEventListener: vi.fn(),
    removeEventListener: vi.fn(),
  }));
});

afterEach(async () => {
  vi.unstubAllGlobals();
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
      />,
      root,
    );
    const rows = [...root.querySelectorAll("li")];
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
      />,
      root,
    );
    const button = root.querySelector("ol button")!;
    expect(button.querySelector("em")?.textContent).toBe("(no text)");
    expect(button.getAttribute("aria-label")).toBe("(no text)");
    expect(button.getAttribute("title")).toBe("(no text)");
  });

  it("shows expansion controls only while windowed and keeps loaded entries selectable", async () => {
    const root = roots.create();
    const onSelect = vi.fn();
    const loadMore = vi.fn();
    const loadAll = vi.fn();
    const render = (start: number, expanding: boolean) => {
      roots.render(
        <ConversationOutline
          entries={entries}
          historyWindow={{ start, expanding, loadMore, loadAll }}
          onSelect={onSelect}
          onClose={vi.fn()}
        />,
        root,
      );
    };
    const controls = () => [
      ...root.querySelectorAll<HTMLButtonElement>(".history-window-row button"),
    ];
    render(0, false);
    expect(controls()).toHaveLength(0);

    render(10, true);
    expect(controls().map((button) => button.disabled)).toEqual([true, true]);
    expect(
      root.querySelector(".history-window-row .session-loading-progress"),
    ).not.toBeNull();
    await act(() => {
      root.querySelector<HTMLButtonElement>("ol button")!.click();
    });
    expect(loadMore).not.toHaveBeenCalled();
    expect(loadAll).not.toHaveBeenCalled();
    expect(onSelect).toHaveBeenCalledExactlyOnceWith(entries[0]);

    render(10, false);
    expect(controls().map((button) => button.textContent.trim())).toEqual([
      "Load more",
      "Load all",
    ]);
    expect(controls().map((button) => button.disabled)).toEqual([false, false]);
    await act(() => {
      controls()[0]!.click();
      controls()[1]!.click();
    });
    expect(loadMore).toHaveBeenCalledOnce();
    expect(loadAll).toHaveBeenCalledOnce();
  });
});
