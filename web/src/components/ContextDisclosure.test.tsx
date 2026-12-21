/** @vitest-environment jsdom */

import { createRef } from "preact";
import { beforeAll, describe, expect, it, vi } from "vitest";
import { act } from "preact/test-utils";
import type { AgentContextEvent } from "../protocol";
import { reduceMessage } from "../sessionReducer";
import { actPoll, ownedRoots } from "../test-support/preactAct";
import { withTaskLinks } from "../test-support/taskLinks";
import { makeTaskState, type Block, type DisplayMessage } from "../types";
import styles from "../styles.css?raw";
import { ContextDisclosure } from "./ContextDisclosure";
import { MessageList } from "./MessageList";
import { ToolCall } from "./ToolCall";
import { configureInstalledBytesParser } from "./ToolCall.shellSourceTree.fixture";

const roots = ownedRoots();

function context(
  uuid: string,
  category: string,
  ...modelText: string[]
): AgentContextEvent {
  return {
    type: "agent/context",
    uuid,
    category,
    kind: "model_context",
    model_text: modelText,
    owner: { kind: "message", id: "prompt" },
  };
}

function prompt(id: string): DisplayMessage {
  return { id, type: "user", content: [{ type: "text", text: id }] };
}

function renderTimeline(
  messages: DisplayMessage[],
  blocks = new Map<string, Block>(),
) {
  const root = roots.create();
  const task = { ...makeTaskState(1), messages, blocks };
  roots.render(
    withTaskLinks(
      <MessageList
        containerRef={createRef()}
        taskTid={1}
        messages={messages}
        taskUuid={task.uuid}
        replacementEvents={new Map()}
        isProcessing={false}
        bandStatus=""
      />,
      { tasks: new Map([[task.uuid, task]]) },
    ),
    root,
  );
  return root;
}

describe("ContextDisclosure", () => {
  it("limits body height and ellipsizes the setup names", async () => {
    const root = roots.create();
    roots.render(
      <ContextDisclosure
        variant="setup"
        records={[context("1", "hook_additional_context", "text")]}
      />,
      root,
    );

    const details = root.querySelector("details")!;
    const summary = details.querySelector("summary")!;
    await act(() => {
      summary.click();
    });
    await actPoll({
      description: "the disclosure body to mount",
      ready: () => details.querySelector("section") !== null,
    });

    const declarations = (element: Element) =>
      styles.match(
        new RegExp(`^\\.${element.className}\\s*\\{([^}]*)\\}`, "m"),
      )?.[1];
    const body = details.querySelector("section")!.parentElement!;
    expect(declarations(body)).toMatch(
      /^\s*max-height:\s*min\(45dvh, 360px\);/m,
    );
    expect(declarations(body)).toMatch(/^\s*overflow:\s*auto;/m);
    expect(summary.querySelector(".disclosure-icon > svg")).not.toBeNull();
    expect(
      declarations(summary.querySelector(".context-disclosure-names")!),
    ).toMatch(/^\s*text-overflow:\s*ellipsis;/m);
  });

  it("mounts ordered sections with literal model text only while open", async () => {
    const root = roots.create();
    const literal = "<system-reminder>\n<b>x</b>\n</system-reminder>";
    roots.render(
      <ContextDisclosure
        variant="line"
        records={[
          context("1", "hook_additional_context", literal, "**unchanged**"),
          context("2", "date", "Today"),
        ]}
      />,
      root,
    );

    const details = root.querySelector<HTMLDetailsElement>(
      "details.context-disclosure.context-disclosure-line",
    )!;
    const summary = details.querySelector("summary")!;
    expect(details.open).toBe(false);
    expect(details.children).toHaveLength(1);
    expect(summary.textContent).toBe("Context: hook_additional_context, date");

    await act(() => {
      summary.click();
    });
    await actPoll({
      description: "the context body to mount after the native toggle",
      ready: () => details.querySelector(".context-disclosure-body") !== null,
    });
    expect(details.open).toBe(true);
    const sections = details.querySelectorAll(
      ".context-disclosure-body > section",
    );
    expect(
      Array.from(sections, (section) => ({
        category: section.querySelector("strong")?.textContent,
        entries: Array.from(
          section.querySelectorAll("pre"),
          (pre) => pre.textContent,
        ),
      })),
    ).toEqual([
      {
        category: "hook_additional_context",
        entries: [literal, "**unchanged**"],
      },
      { category: "date", entries: ["Today"] },
    ]);
    expect(details.querySelector("pre *")).toBeNull();

    await act(() => {
      summary.click();
    });
    await actPoll({
      description: "the context body to unmount after closing",
      ready: () => details.children.length === 1,
    });
    expect(details.open).toBe(false);
  });

  it("lists every distinct category in arrival order and counts UTF-8 bytes", () => {
    const root = roots.create();
    const categories = [
      "model",
      "environment",
      "hook_additional_context",
      "instructions",
      "date",
      "file",
      "session_context",
      "model",
      "environment",
    ];
    const names = categories.slice(0, 7).join(", ");
    const records = categories.map((category, index) =>
      context(
        String(index),
        category,
        ...(index === 0 ? ["🙂".repeat(7500), "é".repeat(500)] : [""]),
      ),
    );
    roots.render(<ContextDisclosure records={records} variant="setup" />, root);

    const summary = root.querySelector(".context-disclosure-setup > summary")!;
    expect(summary.getAttribute("title")).toBe(names);
    expect(
      summary.querySelector(".context-disclosure-names")?.textContent,
    ).toBe(`Session context: ${names}`);
    expect(
      summary.querySelector(".context-disclosure-size")?.textContent.trim(),
    ).toBe("(9 · 31 KB)");
  });

  it.each([
    { modelText: "€".repeat(333), size: "999 B" },
    { modelText: "€".repeat(333) + "a", size: "1 KB" },
  ])("shows $size at the UTF-8 byte threshold", ({ modelText, size }) => {
    const root = roots.create();
    roots.render(
      <ContextDisclosure
        records={[context("1", "date", modelText)]}
        variant="setup"
      />,
      root,
    );
    expect(
      root.querySelector(".context-disclosure-size")?.textContent.trim(),
    ).toBe(`(1 · ${size})`);
  });
});

describe("MessageList context placement", () => {
  it("puts session setup immediately before the first prompt", () => {
    const root = renderTimeline([
      { ...prompt("first"), setupContext: [context("1", "model", "Setup")] },
      prompt("next"),
    ]);
    const message = root.querySelector("#msg-first")!;
    expect(
      message.previousElementSibling?.matches(
        "details.context-disclosure-setup",
      ),
    ).toBe(true);
    expect(root.querySelectorAll(".context-disclosure")).toHaveLength(1);
  });

  it("puts post-compaction setup immediately below the banner", () => {
    const root = renderTimeline([
      prompt("first"),
      {
        id: "boundary",
        type: "compact_boundary",
        content: [],
        setupContext: [context("1", "file", "Restored file")],
      },
      prompt("next"),
    ]);
    const banner = root.querySelector("#msg-boundary")!;
    expect(banner.querySelector(".compact-label")?.textContent).toBe(
      "Context Compacted",
    );
    expect(
      banner.nextElementSibling?.matches("details.context-disclosure-setup"),
    ).toBe(true);
    expect(root.querySelectorAll(".context-disclosure")).toHaveLength(1);
  });

  it("shows a later prompt's context below its content and restores it after View source", async () => {
    const record = context("1", "date", "Today");
    const root = renderTimeline([
      prompt("first"),
      {
        ...prompt("later"),
        contextRecords: [record],
        rawSource: record,
        seq: 2,
      },
    ]);
    const message = root.querySelector("#msg-later")!;
    const line = () => message.querySelector(".context-disclosure-line");
    expect(line()?.previousElementSibling?.textContent).toContain("later");
    expect(line()?.querySelector("summary")?.textContent).toBe("Context: date");
    expect(root.querySelector("#msg-first .context-disclosure")).toBeNull();

    const sourceButton = message.querySelector<HTMLButtonElement>(
      'button[title="View source"]',
    )!;
    await act(() => {
      sourceButton.click();
    });
    expect(line()).toBeNull();
    expect(message.querySelector(".source-event-type")?.textContent).toBe(
      "agent/context",
    );

    await act(() => {
      sourceButton.click();
    });
    expect(line()?.querySelector("summary")?.textContent).toBe("Context: date");
  });

  it("renders no disclosure for messages without context", () => {
    const root = renderTimeline([prompt("first"), prompt("later")]);
    expect(root.querySelectorAll(".user-message")).toHaveLength(2);
    expect(root.querySelector(".context-disclosure")).toBeNull();
  });

  it.each(["codex", "copilot"])(
    "keeps the %s compaction banner without a uuid",
    (agent) => {
      const state = reduceMessage(
        { ...makeTaskState(1), driver: agent },
        {
          type: "session/compacted",
          compact_metadata: { trigger: "manual", pre_tokens: 15 },
        },
        1,
      );
      const root = renderTimeline(state.messages, state.blocks);
      const banner = root.querySelector(".compact-boundary-message")!;
      expect(banner.textContent).toBe(
        "Context Compacted[manual]15 tokens before",
      );
      expect(root.querySelector(".context-disclosure")).toBeNull();
    },
  );
});

describe("ToolCall context footer", () => {
  beforeAll(configureInstalledBytesParser);
  it("stays beneath stdout when Result opens and stays visible when Result closes", async () => {
    const id = "shell";
    const root = renderTimeline(
      [{ id: "reply", type: "assistant", content: [], blockIds: [id] }],
      new Map([
        [
          id,
          {
            type: "tool_use",
            itemId: id,
            creationOrder: 1,
            name: "Bash",
            driver: "claude",
            text: "",
            input: { command: "echo stdout-marker" },
            completed: true,
            result: { toolUseId: id, content: "stdout-marker" },
            contextRecords: [
              {
                ...context("1", "file", "File context"),
                owner: { kind: "tool", id },
              },
              {
                ...context("2", "hook_additional_context", "Hook context"),
                owner: { kind: "tool", id },
              },
            ],
          },
        ],
      ]),
    );
    const tool = root.querySelector(".tool-call")!;
    const footer = tool.querySelector("details.context-disclosure-footer")!;
    const result = tool.querySelector("[data-testid='tool-result']")!;
    const header = result.querySelector<HTMLElement>(".tool-result-header")!;
    const stdout = () => result.querySelector(".tool-result-container");
    expect(footer.querySelector("summary")?.textContent).toBe(
      "+ file, hook_additional_context",
    );
    expect(footer.previousElementSibling).toBe(result);
    expect(tool.lastElementChild).toBe(footer);

    // Claude Bash results may start expanded. Drive the UI to a known collapsed state.
    if (stdout())
      await act(() => {
        header.click();
      });
    expect(stdout()).toBeNull();
    expect(tool.lastElementChild).toBe(footer);

    await act(() => {
      header.click();
    });
    expect(stdout()?.textContent).toContain("stdout-marker");
    expect(footer.previousElementSibling).toBe(result);
    expect(tool.lastElementChild).toBe(footer);

    await act(() => {
      header.click();
    });
    expect(stdout()).toBeNull();
    expect(tool.lastElementChild).toBe(footer);
  });

  it("skips rendering for the same records array and renders for a replacement array", () => {
    const root = roots.create();
    const input = { command: "echo stdout" };
    const readContent = vi.fn(() => "stdout");
    const result = {
      toolUseId: "shell",
      get content() {
        return readContent();
      },
    };
    const records = [context("1", "file", "First")];
    const draw = (contextRecords: AgentContextEvent[]) => {
      roots.render(
        <ToolCall
          name="Bash"
          driver="claude"
          input={input}
          result={result}
          contextRecords={contextRecords}
        />,
        root,
      );
    };
    draw(records);
    expect(readContent).toHaveBeenCalled();
    readContent.mockClear();

    draw(records);
    expect(readContent).not.toHaveBeenCalled();

    draw([...records]);
    expect(readContent).toHaveBeenCalled();
    draw([...records, context("2", "date", "Today")]);
    expect(
      root.querySelector(".context-disclosure-footer summary")?.textContent,
    ).toBe("+ file, date");
  });
});
