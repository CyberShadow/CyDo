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
    badge: { label: "Task prompt", class: "meta meta-kind" },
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
      "Task promptQuestion",
      "Working",
      "Answer",
    ]);
  });

  it("uses the transcript badge modifiers for system and synthetic labels", () => {
    const root = roots.create();
    roots.render(
      <ConversationOutline
        entries={[
          entries[0]!,
          {
            ...entries[0]!,
            key: "generated",
            badge: { label: "synthetic", class: "synthetic" },
          },
        ]}
        onSelect={vi.fn()}
        onClose={vi.fn()}
      />,
      root,
    );
    const badges = [...root.querySelectorAll(".user-message .meta-badge")];
    expect(badges.map((badge) => [badge.className, badge.textContent])).toEqual(
      [
        ["meta-badge meta meta-kind", "Task prompt"],
        ["meta-badge synthetic", "synthetic"],
      ],
    );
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
