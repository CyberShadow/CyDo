import {
  createSuggestionChipStore,
  SuggestionChipContext,
} from "./SuggestionChip";
/** @vitest-environment jsdom */

import { beforeAll, describe, expect, it, vi } from "vitest";
import { render, type ComponentProps } from "preact";
import { withTaskLinks } from "../test-support/taskLinks";
import { ownedRoots } from "../test-support/preactAct";
import styles from "../styles.css?raw";
import { configureTreeSitterAssets } from "../lib/treeSitterRuntime";
import { installedTreeSitterBytes } from "../test-support/treeSitterAssets";
import { act } from "preact/test-utils";
import renderToString from "preact-render-to-string";
import { reduceMessage } from "../sessionReducer";
import { makeTaskState } from "../types";
import { TaskDiagnosticView } from "./TaskDiagnosticView";
import { DevModeContext } from "../devMode";
import type { Block, DisplayMessage } from "../types";
import { AssistantMessage } from "./AssistantMessage";

const roots = ownedRoots();

function AssistantMessageWithTaskLinks(
  props: ComponentProps<typeof AssistantMessage>,
) {
  return withTaskLinks(<AssistantMessage {...props} />);
}

function renderAssistantMessage(message: DisplayMessage, block: Block): string {
  return renderToString(
    <DevModeContext.Provider value={false}>
      <AssistantMessageWithTaskLinks
        message={message}
        resolvedBlocks={[block]}
        onViewFile={() => {}}
        semanticSelectors={false}
      />
    </DevModeContext.Provider>,
  );
}

it("preserves line breaks in the transcript denial reason", () => {
  const root = roots.create();
  const itemId = "denied-read";
  const reason =
    "The path is outside the workspace.\n\nChoose a workspace file.";
  roots.render(
    <>
      <style>{styles.replace(/^@import .*;$/gm, "")}</style>
      <AssistantMessageWithTaskLinks
        message={{
          id: "denied-message",
          type: "assistant",
          content: [],
          blockIds: [itemId],
          streaming: false,
        }}
        resolvedBlocks={[
          {
            itemId,
            type: "tool_use",
            name: "Read",
            driver: "claude",
            text: "",
            input: { file_path: "/sample/read.txt" },
            completed: true,
            creationOrder: 0,
            denial: { by: "classifier", reason },
          },
        ]}
        semanticSelectors={false}
      />
    </>,
    root,
  );

  const displayed = root.querySelector(".tool-denial-reason")!;
  expect(displayed.textContent).toBe(
    `Blocked by the auto mode classifier: ${reason}`,
  );
  expect(getComputedStyle(displayed).whiteSpace).toBe("pre-wrap");
});

it("links an enriched task spec and updates its live status before the tool result", async () => {
  const itemId = "task-call";
  const message: DisplayMessage = {
    id: "task-message",
    type: "assistant",
    content: [],
    blockIds: [itemId],
    streaming: true,
  };
  const resolvedBlocks: Block[] = [
    {
      itemId,
      type: "tool_use",
      name: "Task",
      toolServer: "cydo",
      driver: "claude",
      text: "",
      input: {
        tasks: [
          {
            task_type: "research",
            description: "Investigate",
            prompt: "Review the issue",
          },
        ],
      },
      completed: false,
      creationOrder: 0,
    },
  ];
  const container = document.createElement("div");
  const props = {
    message,
    resolvedBlocks,
    onViewFile: () => {},
    semanticSelectors: false,
  };
  const linkSelector = 'a.task-link-row[data-testid="cydo-task-spec-open"]';
  const enrichedProps = {
    ...props,
    itemEnrichments: new Map([
      [`task-message:${itemId}`, { spawnedTids: new Map([[0, 7]]) }],
    ]),
  };
  const task = {
    ...makeTaskState(7, true, false, "Live title"),
    isProcessing: true,
  };
  vi.stubGlobal("CSS", { escape: (value: string) => value });

  try {
    await act(() => {
      render(<AssistantMessageWithTaskLinks {...props} />, container);
    });
    expect(container.textContent).toContain("Investigate");
    expect(container.querySelector(linkSelector)).toBeNull();

    const renderWithTask = (liveTask: typeof task) =>
      act(() => {
        render(
          withTaskLinks(<AssistantMessage {...enrichedProps} />, {
            tasks: new Map([["7", liveTask]]),
          }),
          container,
        );
      });

    await renderWithTask(task);
    const header = container.querySelector(linkSelector)!;
    expect(header.getAttribute("href")).toBe("/task/7");
    expect(header.querySelector(".task-link-title")?.textContent).toBe(
      "Investigate",
    );
    expect(header.querySelector(".task-link-status")?.textContent).toBe(
      "Running",
    );

    await renderWithTask({
      ...task,
      alive: false,
      isProcessing: false,
      status: "completed",
    });
    expect(container.querySelector(linkSelector)).toBe(header);
    expect(header.querySelector(".task-link-status")?.textContent).toBe("Done");
  } finally {
    await act(() => {
      render(null, container);
    });
    vi.unstubAllGlobals();
  }
});

it("shows the target link when only the message's item enrichments change", async () => {
  const itemId = "answer-call";
  const message: DisplayMessage = {
    id: "answer-message",
    type: "assistant",
    content: [],
    blockIds: [itemId],
    streaming: true,
  };
  const resolvedBlocks: Block[] = [
    {
      itemId,
      type: "tool_use",
      name: "Answer",
      toolServer: "cydo",
      driver: "claude",
      text: "",
      input: { qid: 3, message: "Proceed" },
      completed: false,
      creationOrder: 0,
    },
  ];
  const props = {
    message,
    resolvedBlocks,
    onViewFile: () => {},
    semanticSelectors: false,
  };
  const container = document.createElement("div");
  const linkSelector = '[data-testid="cydo-call-target-open"]';

  try {
    await act(() => {
      render(<AssistantMessageWithTaskLinks {...props} />, container);
    });
    expect(container.querySelector(linkSelector)).toBeNull();

    await act(() => {
      render(
        <AssistantMessageWithTaskLinks
          {...props}
          itemEnrichments={
            new Map([[`answer-message:${itemId}`, { targetTid: 7 }]])
          }
        />,
        container,
      );
    });
    expect(container.querySelector(linkSelector)?.getAttribute("href")).toBe(
      "/task/7",
    );
  } finally {
    await act(() => {
      render(null, container);
    });
  }
});

it("updates the target href when routing changes with identical message props", () => {
  const itemId = "ask-call";
  const props: ComponentProps<typeof AssistantMessage> = {
    message: {
      id: "ask-message",
      type: "assistant",
      content: [],
      blockIds: [itemId],
      streaming: true,
    },
    resolvedBlocks: [
      {
        itemId,
        type: "tool_use",
        name: "Ask",
        toolServer: "cydo",
        driver: "claude",
        text: "",
        input: { tid: 7, message: "Proceed?" },
        completed: false,
        creationOrder: 0,
      },
    ],
    onViewFile: () => {},
    semanticSelectors: false,
  };
  const root = roots.create();
  const linkSelector = '[data-testid="cydo-call-target-open"]';

  roots.render(
    withTaskLinks(<AssistantMessage {...props} />, {
      getTaskHref: (id) => `/a/task/${id}`,
    }),
    root,
  );
  expect(root.querySelector(linkSelector)?.getAttribute("href")).toBe(
    "/a/task/7",
  );

  roots.render(
    withTaskLinks(<AssistantMessage {...props} />, {
      getTaskHref: (id) => `/b/task/${id}`,
    }),
    root,
  );
  expect(root.querySelector(linkSelector)?.getAttribute("href")).toBe(
    "/b/task/7",
  );
});

it.each([false, true])(
  "preserves Markdown when streaming completes (show source: %s)",
  async (showSource) => {
    const block: Block = {
      itemId: "reply-text",
      type: "text",
      text: "Hello **world**.",
      completed: false,
      creationOrder: 0,
    };
    const root = roots.create();
    const renderReply = (completed: boolean) =>
      act(() => {
        render(
          <AssistantMessageWithTaskLinks
            message={{
              id: "reply",
              type: "assistant",
              content: [],
              blockIds: [block.itemId],
              streaming: !completed,
            }}
            resolvedBlocks={[{ ...block, completed }]}
            onViewFile={() => {}}
            semanticSelectors
          />,
          root,
        );
      });

    await renderReply(false);
    const selector = showSource
      ? ".markdown-raw"
      : '[data-testid="assistant-text"]';
    if (showSource) {
      const toggle = root.querySelector<HTMLButtonElement>(
        "button.markdown-toggle-btn",
      )!;
      await act(() => {
        toggle.click();
      });
    }
    const streamingNode = root.querySelector(selector)!;
    expect(streamingNode.isConnected).toBe(true);

    await renderReply(true);

    expect(streamingNode.isConnected).toBe(true);
    expect(root.querySelector(selector)).toBe(streamingNode);
  },
);

describe("AssistantMessage diagnostic blocks", () => {
  it("renders the diagnostic subject and Markdown body with warning styling", () => {
    const html = renderAssistantMessage(
      {
        id: "diagnostic-msg-1",
        type: "assistant",
        content: [],
        blockIds: ["diagnostic-1"],
        streaming: false,
        nextCreationOrder: 1,
      },
      {
        itemId: "diagnostic-1",
        type: "diagnostic",
        severity: "warning",
        subject: "Agent error (retrying)",
        text: "Try **again** shortly.",
        completed: true,
        creationOrder: 0,
      },
    );

    expect(html).toContain("warning-block");
    expect(html).toContain("Agent error (retrying)");
    expect(html).toContain("Try <strong>again</strong> shortly.");
  });

  it.each([
    ["info", "info", "Agent notice", "system-status-message"],
    ["notice", "info", "Agent notice", "system-status-message"],
    ["warning", "warning", "Agent notice", "warning-block"],
    ["suggestion", "warning", "Agent suggestion", "warning-block"],
  ] as const)(
    "renders Claude %s with the expected notice style",
    (_level, severity, subject, style) => {
      const html = renderToString(
        <TaskDiagnosticView
          severity={severity}
          subject={subject}
          body="Informational content"
        />,
      );
      expect(html).toMatch(new RegExp(`class="(?:[^"]* )?${style}(?: |")`));
      expect(html).not.toMatch(
        /class="(?:[^"]* )?(?:system-message|error-block)(?: |")/,
      );
    },
  );

  it("renders the captured stdout-only failure live and after replay", () => {
    const notice = {
      type: "agent/notice",
      severity: "error",
      subject: "SessionStart:startup failed (exit code 1)",
      body: "",
      stdout: "probe-stdout-only",
      collapsible: true,
    } as const;
    const live = { ...notice, output: "probe-stdout-only" };
    const history = {
      ...notice,
      stderr: "Failed with non-blocking status code: No stderr output",
    };

    for (const event of [live, history]) {
      const state = reduceMessage(makeTaskState(1), event, 0, undefined, {
        rowBase: null,
      });
      const message = state.messages[0]!;
      const html = renderToString(
        <TaskDiagnosticView {...message.diagnostic!} body="" />,
      );
      expect(html).toContain("<div>stdout</div><pre>probe-stdout-only</pre>");
      expect(html).not.toContain("<div>output</div>");
      if (event === history)
        expect(html).toContain(
          "<div>stderr</div><pre>Failed with non-blocking status code: No stderr output</pre>",
        );
      else expect(html).not.toContain("<div>stderr</div>");
    }
  });

  it("renders each long hook stream in its own labeled block inside the disclosure", () => {
    const stdout = "line 1\nline 2\nline 3\nline 4\nline 5\n**line 6**";
    const html = renderAssistantMessage(
      {
        id: "hook-message",
        type: "assistant",
        content: [],
        blockIds: ["hook-notice"],
      },
      {
        itemId: "hook-notice",
        type: "diagnostic",
        severity: "error",
        subject: "SessionStart:startup failed (exit code 1)",
        text: "",
        hookOutput: {
          stdout,
          stderr: "failure detail",
          output: "hook diagnostic",
        },
        completed: true,
        creationOrder: 0,
      },
    );

    expect(html).toContain("SessionStart:startup failed (exit code 1)");
    const details = html.match(
      /<details class="result-details"><summary>Hook output<\/summary>([\s\S]*?)<\/details>/,
    )?.[1];
    expect(details).toContain(`<div>stdout</div><pre>${stdout}</pre>`);
    expect(details).toContain("<div>stderr</div><pre>failure detail</pre>");
    expect(details).toContain("<div>output</div><pre>hook diagnostic</pre>");
  });

  it("keeps equal stdout and stderr blocks while omitting duplicate output", () => {
    const html = renderToString(
      <TaskDiagnosticView
        severity="error"
        subject="Hook failed"
        body=""
        hookOutput={{
          stdout: "same text",
          stderr: "same text",
          output: "same text",
        }}
      />,
    );
    expect(html).toContain("<div>stdout</div><pre>same text</pre>");
    expect(html).toContain("<div>stderr</div><pre>same text</pre>");
    expect(html).not.toContain("<div>output</div>");
  });
});

it("renders command output as literal aligned assistant text", () => {
  const text =
    "\n**literal**  [label](https://example.invalid)\nkey          value";
  const state = reduceMessage(makeTaskState(1), {
    type: "agent/command_output",
    text,
  });
  const message = state.messages[0]!;
  const html = renderAssistantMessage(
    message,
    state.blocks.get(message.blockIds![0]!)!,
  );
  expect(html).toContain('class="message assistant-message"');
  expect(html).toContain(
    '<pre class="text-content command-output"><span>\n**literal**  [label](https://example.invalid)\nkey          value</span></pre>',
  );
  expect(html).not.toMatch(/<(?:strong|a)\b/);
});

describe("AssistantMessage thinking blocks", () => {
  const message: DisplayMessage = {
    id: "thinking-msg-1",
    type: "assistant",
    content: [],
    blockIds: ["thinking-1"],
    streaming: false,
    nextCreationOrder: 1,
  };
  const thinking: Block = {
    itemId: "thinking-1",
    type: "thinking",
    text: "Checking the **fixture**.",
    completed: true,
    creationOrder: 0,
  };

  it("renders narration as text with a summary badge", () => {
    const html = renderAssistantMessage(message, {
      ...thinking,
      narration: true,
    });

    expect(html).toContain('data-testid="assistant-narration"');
    expect(html).toContain('class="markdown text-content"');
    expect(html).toContain("Checking the <strong>fixture</strong>.");
    expect(html).toContain('class="meta-badge summary"');
  });

  it("renders other thinking without the badge", () => {
    const html = renderAssistantMessage(message, thinking);

    expect(html).toContain("thinking-text");
    expect(html).not.toContain("assistant-narration");
    expect(html).not.toContain("meta-badge");
  });
});

describe("backgrounding a foreground tool call", () => {
  beforeAll(() => {
    configureTreeSitterAssets(installedTreeSitterBytes);
  });

  const nativeTask = {
    taskId: "bash-task",
    foreground: true,
    status: "running",
  };
  const bash: Block = {
    itemId: "bash-call",
    type: "tool_use",
    name: "Bash",
    driver: "claude",
    text: "",
    input: { command: "echo hello" },
    completed: true,
    creationOrder: 0,
    nativeTask,
  };
  const message: DisplayMessage = {
    id: "bash-message",
    type: "assistant",
    content: [],
    blockIds: [bash.itemId],
    streaming: true,
  };
  const props = {
    message,
    resolvedBlocks: [bash],
    onViewFile: () => {},
    semanticSelectors: false,
  };
  const selector = "button.btn-background";

  it("requests backgrounding once and leaves the tool input collapsed", async () => {
    const root = roots.create();
    const onBackgroundToolCall = vi.fn();
    roots.render(
      <AssistantMessageWithTaskLinks
        {...props}
        onBackgroundToolCall={onBackgroundToolCall}
      />,
      root,
    );

    expect(root.querySelectorAll(selector)).toHaveLength(1);
    const button = root.querySelector<HTMLButtonElement>(selector)!;
    expect(button.textContent).toBe("Background");
    expect(button.disabled).toBe(false);
    const header = root.querySelector<HTMLElement>(".tool-header")!;
    expect(header.nextElementSibling?.textContent).toContain("echo hello");
    await act(() => {
      header.click();
    });
    expect(header.nextElementSibling).toBeNull();

    await act(() => {
      button.click();
    });
    expect(button.disabled).toBe(true);
    await act(() => {
      button.click();
    });
    expect(onBackgroundToolCall).toHaveBeenCalledExactlyOnceWith(bash.itemId);
    expect(header.nextElementSibling).toBeNull();
  });

  it.each([
    { reason: "there is no callback", block: bash, callback: undefined },
    {
      reason: "the task is already in the background",
      block: { ...bash, nativeTask: { ...nativeTask, foreground: false } },
      callback: vi.fn(),
    },
    {
      reason: "the task has completed",
      block: { ...bash, nativeTask: { ...nativeTask, status: "completed" } },
      callback: vi.fn(),
    },
    {
      reason: "the tool has returned a result",
      block: { ...bash, result: { toolUseId: bash.itemId, content: "hello" } },
      callback: vi.fn(),
    },
  ])("hides the control when $reason", ({ block, callback }) => {
    const root = document.createElement("div");
    root.innerHTML = renderToString(
      <AssistantMessageWithTaskLinks
        {...props}
        resolvedBlocks={[block]}
        onBackgroundToolCall={callback}
      />,
    );

    expect(root.querySelector(selector)).toBeNull();
  });

  it.each([true, false])(
    "shows the empty-stdout Bash notice only for a background task (%s)",
    (backgrounded) => {
      const notice =
        "Command was manually backgrounded by user with ID: task. Output is being written to: /tmp/task.output";
      const root = document.createElement("div");
      root.innerHTML = renderToString(
        <AssistantMessageWithTaskLinks
          {...props}
          resolvedBlocks={[
            {
              ...bash,
              result: {
                toolUseId: bash.itemId,
                content: notice,
                toolResult: {
                  stdout: "",
                  ...(backgrounded && { backgroundTaskId: "task" }),
                },
              },
            },
          ]}
        />,
      );

      const drawer = root.querySelector(".tool-result-container");
      if (backgrounded) {
        expect(drawer?.textContent.trim()).toBe(notice);
      } else {
        expect(drawer).toBeNull();
      }
    },
  );

  it("offers the control inside a sub-agent frame", () => {
    const agent: Block = {
      ...bash,
      itemId: "agent-call",
      name: "Task",
      input: { description: "Run a command" },
      nativeTask: undefined,
    };
    const task = makeTaskState(1);
    task.blocks = new Map([[bash.itemId, bash]]);
    const root = document.createElement("div");
    root.innerHTML = renderToString(
      withTaskLinks(
        <AssistantMessage
          {...props}
          message={{
            ...message,
            id: "agent-message",
            blockIds: [agent.itemId],
          }}
          resolvedBlocks={[agent]}
          childrenByTool={new Map([[agent.itemId, [message]]])}
          taskUuid={task.uuid}
          onBackgroundToolCall={vi.fn()}
        />,
        { tasks: new Map([[task.uuid, task]]) },
      ),
    );

    expect(
      root.querySelectorAll(`.sub-agent-messages ${selector}`),
    ).toHaveLength(1);
  });
});

describe("backgrounding a blocked CyDo Task call", () => {
  const block: Block = {
    itemId: "task-call",
    type: "tool_use",
    name: "Task",
    toolServer: "cydo",
    driver: "claude",
    text: "",
    input: {
      tasks: [
        { task_type: "research", description: "Investigate", prompt: "Review" },
      ],
    },
    completed: true,
    creationOrder: 0,
  };
  const message: DisplayMessage = {
    id: "task-message",
    type: "assistant",
    content: [],
    blockIds: [block.itemId],
    streaming: true,
  };
  const props = {
    message,
    resolvedBlocks: [block],
    onViewFile: () => {},
    semanticSelectors: false,
    itemEnrichments: new Map([
      [
        `${message.id}:${block.itemId}`,
        {
          waiting: {
            batches: [{ running: [2], finished: 0, batch_id: 1 }],
            questions: [],
            queued_events: 0,
          },
        },
      ],
    ]),
  };
  const selector = "button.btn-background";

  it("requests backgrounding with the blocked call's item ID", async () => {
    const root = roots.create();
    const onBackgroundToolCall = vi.fn();
    roots.render(
      <AssistantMessageWithTaskLinks
        {...props}
        onBackgroundToolCall={onBackgroundToolCall}
      />,
      root,
    );

    expect(root.querySelectorAll(selector)).toHaveLength(1);
    await act(() => {
      root.querySelector<HTMLButtonElement>(selector)!.click();
    });
    expect(onBackgroundToolCall).toHaveBeenCalledExactlyOnceWith(block.itemId);
  });

  it.each([
    {
      reason: "the tool has returned a result",
      overrides: {
        resolvedBlocks: [
          { ...block, result: { toolUseId: block.itemId, content: "done" } },
        ],
      },
    },
    {
      reason: "the call has no waiting enrichment",
      overrides: { itemEnrichments: undefined },
    },
    {
      reason: "the task is ending",
      overrides: { taskEnding: true },
    },
    {
      reason: "there is no callback",
      overrides: { onBackgroundToolCall: undefined },
    },
  ])("hides the control when $reason", ({ overrides }) => {
    const root = document.createElement("div");
    root.innerHTML = renderToString(
      <AssistantMessageWithTaskLinks
        {...props}
        onBackgroundToolCall={vi.fn()}
        {...overrides}
      />,
    );

    expect(root.querySelector(selector)).toBeNull();
  });

  it("renders one control when both CyDo and native backgrounding are available", () => {
    const root = document.createElement("div");
    root.innerHTML = renderToString(
      <AssistantMessageWithTaskLinks
        {...props}
        resolvedBlocks={[
          {
            ...block,
            nativeTask: {
              taskId: "native-task",
              foreground: true,
              status: "running",
            },
          },
        ]}
        onBackgroundToolCall={vi.fn()}
      />,
    );

    expect(root.querySelectorAll(selector)).toHaveLength(1);
  });
});

it("renders formatted nested suggestions as prose under a live parent", () => {
  const task = makeTaskState(1);
  const tool: Block = {
    itemId: "agent-call",
    type: "tool_use",
    name: "Agent",
    driver: "claude",
    text: "",
    input: { description: "Run the checks" },
    completed: true,
    creationOrder: 1,
  };
  const top: Block = {
    itemId: "parent-text",
    type: "text",
    text: "Try <suggestion>run tests</suggestion>.",
    completed: true,
    creationOrder: 0,
  };
  const child: Block = {
    ...top,
    itemId: "child-text",
    text: "Try <suggestion>run `child tests`</suggestion>.",
    creationOrder: 2,
  };
  task.blocks.set(child.itemId, child);
  const store = createSuggestionChipStore();
  const activate = vi.fn();
  store.setActions({ enabled: true, activate });
  const result = document.createElement("div");
  result.innerHTML = renderToString(
    withTaskLinks(
      <SuggestionChipContext.Provider value={store}>
        <AssistantMessage
          topLevelSuggestionActions
          message={{
            id: "parent",
            type: "assistant",
            content: [],
            blockIds: [top.itemId, tool.itemId],
          }}
          taskUuid={task.uuid}
          resolvedBlocks={[top, tool]}
          childrenByTool={
            new Map([
              [
                tool.itemId,
                [
                  {
                    id: "child",
                    type: "assistant",
                    content: [],
                    blockIds: [child.itemId],
                  },
                ],
              ],
            ])
          }
        />
      </SuggestionChipContext.Provider>,
      { tasks: new Map([[task.uuid, task]]) },
    ),
  );

  expect(result.querySelectorAll(".suggestion-chip")).toHaveLength(1);
  const nested = result.querySelector(".sub-agent-messages .markdown")!;
  expect(nested.textContent).toBe("Try run child tests.");
  expect(nested.querySelector("code")?.textContent).toBe("child tests");
  expect(nested.querySelector("p")?.getAttribute("data-markdown")).toBe(
    "Try run `child tests`.",
  );
  expect(nested.querySelector('[role="button"], [draggable]')).toBeNull();
});

it("renders nested messages before the parent tool input completes", () => {
  const task = makeTaskState(1);
  const tool: Block = {
    itemId: "agent-call",
    type: "tool_use",
    name: "task",
    driver: "copilot",
    text: "",
    input: { description: "Run the checks" },
    completed: false,
    creationOrder: 0,
  };
  const child: Block = {
    itemId: "child-text",
    type: "text",
    text: "Checking the logs.",
    completed: true,
    creationOrder: 1,
  };
  task.blocks.set(child.itemId, child);
  const childMessage: DisplayMessage = {
    id: "child",
    type: "assistant",
    content: [],
    blockIds: [child.itemId],
    parentToolUseId: tool.itemId,
  };
  const result = document.createElement("div");
  result.innerHTML = renderToString(
    withTaskLinks(
      <AssistantMessage
        message={{
          id: "parent",
          type: "assistant",
          content: [],
          blockIds: [tool.itemId],
        }}
        taskUuid={task.uuid}
        resolvedBlocks={[tool]}
        childrenByTool={new Map([[tool.itemId, [childMessage]]])}
      />,
      { tasks: new Map([[task.uuid, task]]) },
    ),
  );

  const nested = result.querySelector(".sub-agent-messages");
  expect(nested).not.toBeNull();
  expect(nested?.textContent).toContain(child.text);
});

it.each([
  { history: "owner", tid: 7, childTid: 8 },
  { history: "nested", tid: 8, childTid: 9 },
])(
  "links a replayed $history Task frame by its parent and tool-use ID",
  ({ tid, childTid }) => {
    const itemId = "claude-task-call";
    const state = reduceMessage(
      reduceMessage(
        { ...makeTaskState(tid), configuredDriver: "claude" },
        {
          type: "item/started",
          item_type: "tool_use",
          name: "Task",
          item_id: itemId,
        },
        0,
        undefined,
        { rowBase: 0 },
      ),
      { type: "item/completed", item_id: itemId },
      1,
      undefined,
      { base: 0 },
    );
    const referenced = {
      ...makeTaskState(childTid, true, false, "Inspect the files"),
      parentTid: tid,
      resourceKind: "claude_subagent" as const,
      resourceId: "agent-id",
      resourceToolUseId: itemId,
    };
    const differentParent = {
      ...referenced,
      tid: 10,
      parentTid: 11,
    };
    const differentCall = {
      ...referenced,
      tid: 12,
      resourceToolUseId: "other-call",
    };
    const html = renderToString(
      withTaskLinks(
        <DevModeContext.Provider value={false}>
          <AssistantMessage
            message={state.messages[0]!}
            resolvedBlocks={[...state.blocks.values()]}
            sessionId={tid}
            onViewFile={() => {}}
            semanticSelectors={false}
          />
        </DevModeContext.Provider>,
        {
          tasks: new Map([
            ["10", differentParent],
            ["12", differentCall],
            [String(childTid), referenced],
          ]),
        },
      ),
    );
    const container = document.createElement("div");
    container.innerHTML = html;
    const link = container.querySelector(
      '.tool-header a[data-testid="claude-subagent-open"]',
    );
    expect(link?.getAttribute("href")).toBe(`/task/${childTid}`);
    expect(link?.textContent).toContain("Inspect the files");
  },
);

const subagentTools = [
  {
    driver: "agy",
    toolName: "invoke_subagent",
    resourceKind: "agy_subagent",
    input: { TypeName: "research", Prompt: "Investigate" },
    testId: "agy-subagent-open",
  },
  {
    driver: "copilot",
    toolName: "task",
    resourceKind: "copilot_subagent",
    input: { agent_type: "research", prompt: "Investigate" },
    testId: "copilot-subagent-open",
  },
] as const;

const subagentLinkCases = [
  { view: "owner", taskTid: 7, toolUseId: "owner-call", childTid: 8 },
  { view: "nested", taskTid: 8, toolUseId: "nested-call", childTid: 9 },
  { view: "nonmatching", taskTid: 7, toolUseId: "nested-call", childTid: null },
];

it.each(
  subagentTools.flatMap((tool) =>
    subagentLinkCases.map((linkCase) => ({ ...tool, ...linkCase })),
  ),
)(
  "renders the $driver subagent link for the $view case",
  ({
    driver,
    toolName,
    resourceKind,
    input,
    testId,
    taskTid,
    toolUseId,
    childTid,
  }) => {
    const child = {
      ...makeTaskState(8, true, false, "Research the issue"),
      parentTid: 7,
      resourceKind,
      resourceId: "child-conversation",
      resourceToolUseId: "owner-call",
    };
    const grandchild = {
      ...makeTaskState(9, true, false, "Inspect the files"),
      parentTid: 8,
      resourceKind,
      resourceId: "grandchild-conversation",
      resourceToolUseId: "nested-call",
    };
    const container = document.createElement("div");
    container.innerHTML = renderToString(
      withTaskLinks(
        <DevModeContext.Provider value={false}>
          <AssistantMessage
            message={{
              id: "subagent-invocation",
              type: "assistant",
              content: [],
              blockIds: [toolUseId],
              streaming: false,
            }}
            resolvedBlocks={[
              {
                itemId: toolUseId,
                type: "tool_use",
                name: toolName,
                driver,
                text: "",
                input,
                completed: true,
                creationOrder: 0,
              },
            ]}
            sessionId={taskTid}
            semanticSelectors={false}
          />
        </DevModeContext.Provider>,
        {
          tasks: new Map([
            ["8", child],
            ["9", grandchild],
          ]),
        },
      ),
    );
    const links = container.querySelectorAll(`[data-testid="${testId}"]`);
    expect(Array.from(links, (link) => link.getAttribute("href"))).toEqual(
      childTid === null ? [] : [`/task/${childTid}`],
    );
  },
);
