/** @vitest-environment jsdom */

import { act } from "preact/test-utils";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { ConversationOutlineEntry } from "../conversationOutline";
import { ownedRoots } from "../test-support/preactAct";
import { ConversationOutline } from "./ConversationOutline";

beforeEach(() => {
  vi.stubGlobal("matchMedia", () => ({
    matches: false,
    addEventListener: vi.fn(),
    removeEventListener: vi.fn(),
  }));
});

afterEach(() => {
  vi.unstubAllGlobals();
});

const entries: ConversationOutlineEntry[] = [
  {
    key: "prompt",
    messageKey: "prompt",
    kind: "user",
    preview: "Question",
    final: false,
  },
  {
    key: "text-1",
    messageKey: "reply",
    kind: "agent",
    preview: "Working",
    final: false,
  },
  {
    key: "text-2",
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
      const button = root.querySelector("ol button")!;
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
    const button = root.querySelector("ol button")!;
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
    const button = root.querySelector("ol button")!;
    expect(button.getAttribute("aria-label")).toBe(label);
    expect(button.title).toBe(label);
    expect(button.textContent.trim()).toBe("Task result");
    expect(button.querySelector('[aria-hidden="true"] svg')).toBeTruthy();
  });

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
    expect(controls()).toHaveLength(0);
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
    await act(() => {
      controls()[0]!.click();
      controls()[1]!.click();
    });
    expect(loadMore).toHaveBeenCalledOnce();
    expect(loadAll).toHaveBeenCalledOnce();
  });
});
