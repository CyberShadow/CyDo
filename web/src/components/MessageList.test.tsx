import { withQuestionEvent } from "../routing";
import { fixtureEventStream } from "../testing/isolatedEventFixtures";
import { replay, type HistoryOperation } from "../historyWindowTestHelpers";
import { replayStream } from "../testing/replayStreams";
import recordedWindows from "../testing/window-reference-streams.json";
import { reduceMessage } from "../sessionReducer";
import type { HistoryReferences } from "../frameDispatch";
/** @vitest-environment jsdom */

import { createRef } from "preact";
import { OverlayProvider } from "../overlay";
import { afterEach, describe, expect, it, onTestFinished, vi } from "vitest";
import { stubIntersectionObserver } from "../test-support/controlledIntersectionObserver";
import { heldResponse } from "../test-support/heldResponse";
import { options, render, type ComponentProps, type VNode } from "preact";
import { useLayoutEffect } from "preact/hooks";
import { actPoll, ownedRoots } from "../test-support/preactAct";
import { act } from "preact/test-utils";
import renderToString from "preact-render-to-string";
import { MessageList } from "./MessageList";
import undoIcon from "../icons/undo-14.svg?raw";
import undoFileRevertIcon from "../icons/undo-file-revert-14.svg?raw";
import { LocalFileContext } from "./LocalFileContext";
import { withTaskLinks } from "../test-support/taskLinks";
import { DevModeContext } from "../devMode";
import {
  makeTaskState,
  type Block,
  type DisplayMessage,
  type TaskState,
  type UndoPending,
} from "../types";

import { serverEndpoints } from "../serverEndpoints";
import {
  applyTaskControl,
  enqueueHistoryRequest,
  reduceTaskEvent,
} from "../taskFrames";
import type { AgnosticEvent } from "../protocol";
import type { TaskStatusFile } from "../generated/protocol";
import { TaskStore } from "../taskStore";
import { TaskStoreContext, useTaskProjection } from "../useTaskStore";
import { transcriptFrame } from "../taskProjections";
import { timelineGroupingCalls } from "../lib/timeline";

afterEach(() => {
  Reflect.deleteProperty(Element.prototype, "scrollIntoView");
});
const roots = ownedRoots();

it("offers Un-send for an acknowledged provisional message", () => {
  const root = roots.create();
  const onUnsend = vi.fn();
  roots.render(
    <MessageListWithTaskLinks
      taskTid={1}
      messages={[
        {
          id: "queued",
          type: "user",
          content: [{ type: "text", text: "Queued prompt" }],
          nonce: "queued-nonce",
          pending: true,
          isProvisional: true,
          ackState: 2,
        },
      ]}
      blocks={new Map()}
      replacementEvents={new Map()}
      isProcessing={false}
      bandStatus=""
      onUnsend={onUnsend}
    />,
    root,
  );

  const unsend = root.querySelector<HTMLButtonElement>(".unsend-btn");
  expect(unsend).not.toBeNull();
  unsend!.click();
  expect(onUnsend).toHaveBeenCalledWith(1, "queued-nonce");
});

it.each([
  {
    status: "compacting",
    count: 1234,
    label: `${(1234).toLocaleString()} chars`,
  },
  { status: "compacting", count: 0, label: undefined },
  { status: "compacting", count: undefined, label: undefined },
  { status: "working", count: 1234, label: undefined },
])(
  "renders compaction progress for $status with count $count",
  ({ status, count, label }) => {
    const root = roots.create();
    roots.render(
      <MessageListWithTaskLinks
        taskTid={1}
        messages={[]}
        blocks={new Map()}
        replacementEvents={new Map()}
        isProcessing={status === "working"}
        bandStatus={status}
        compactOutputChars={count}
      />,
      root,
    );
    expect(root.querySelector(".sb-compact-chars")?.textContent).toBe(label);
  },
);

it("opens undo beside the matching message and closes it on a second click", async () => {
  const root = roots.create();
  Object.defineProperty(Element.prototype, "scrollIntoView", {
    configurable: true,
    value: vi.fn(),
  });
  const onUndo = vi.fn();
  const onUndoDismiss = vi.fn();
  const messages = [
    { id: "first", type: "user", content: [], seq: 1 },
    { id: "selected", type: "user", content: [], seq: 2 },
  ] satisfies DisplayMessage[];
  const replacementEvents = new Map<number, AgnosticEvent>(
    messages.map(({ id, seq }) => [
      seq,
      {
        type: "item/started",
        item_type: "user_message",
        item_id: id,
        history_boundary: { anchor: `before:${id}`, kind: "user" },
      },
    ]),
  );

  const onUndoConfirm = vi.fn();
  const blocks = new Map();
  function renderHistory(undoPending: UndoPending | null) {
    roots.render(
      <OverlayProvider>
        <MessageListWithTaskLinks
          taskTid={7}
          messages={messages}
          replacementEvents={replacementEvents}
          historyOperations={{
            fork: {},
            undo: { first_user: "jsonl", user: "jsonl" },
          }}
          blocks={blocks}
          isProcessing={false}
          bandStatus=""
          undoPending={undoPending}
          onUndo={onUndo}
          onUndoConfirm={onUndoConfirm}
          onUndoDismiss={onUndoDismiss}
        />
      </OverlayProvider>,
      root,
    );
  }

  renderHistory(null);
  const firstButton = root.querySelector<HTMLButtonElement>(
    "#msg-first .undo-btn",
  )!;
  const selectedButton = root.querySelector<HTMLButtonElement>(
    "#msg-selected .undo-btn",
  )!;
  expect(selectedButton.getAttribute("aria-expanded")).toBe("false");

  await act(() => {
    selectedButton.click();
  });

  expect(onUndo).toHaveBeenCalledExactlyOnceWith(7, "before:selected");
  renderHistory({
    anchor: "before:selected",
    kind: "requesting",
    requestId: "preview-1",
    retainsPrompt: false,
  });
  expect(root.querySelectorAll(".undo-menu")).toHaveLength(1);
  expect(
    selectedButton.parentElement!.querySelector(".undo-menu"),
  ).not.toBeNull();
  expect(selectedButton.getAttribute("aria-expanded")).toBe("true");
  expect(firstButton.getAttribute("aria-expanded")).toBe("false");

  await act(() => {
    selectedButton.click();
  });

  expect(onUndoDismiss).toHaveBeenCalledExactlyOnceWith(7);
  expect(onUndo).toHaveBeenCalledTimes(1);
  renderHistory(null);
  expect(root.querySelector(".undo-menu")).toBeNull();
  expect(selectedButton.getAttribute("aria-expanded")).toBe("false");
});

type TestMessageListProps = Omit<
  ComponentProps<typeof MessageList>,
  "taskUuid" | "containerRef"
> & {
  blocks: Map<string, Block>;
  outbox?: TaskState["outbox"];
  pendingSeals?: TaskState["pendingSeals"];
  inputState?: TaskState["inputState"];
  store?: TaskStore;
  getTaskEventHref?: NonNullable<
    Parameters<typeof withTaskLinks>[1]
  >["getTaskEventHref"];
};

function MessageListWithTaskLinks({
  blocks,
  outbox = [],
  pendingSeals = [],
  inputState = "stopped",
  store,
  getTaskEventHref,
  ...props
}: TestMessageListProps) {
  const task = {
    ...makeTaskState(props.taskTid),
    messages: props.messages,
    blocks,
    outbox,
    pendingSeals,
    inputState,
  };
  return withTaskLinks(
    <MessageList {...props} taskUuid={task.uuid} containerRef={createRef()} />,
    {
      tasks: new Map([[task.uuid, task]]),
      store,
      getTaskEventHref,
    },
  );
}

describe("MessageList row activation", () => {
  function mountList() {
    const intersections = stubIntersectionObserver();
    onTestFinished(() => {
      vi.unstubAllGlobals();
    });
    const root = roots.create();
    const containerRef = createRef<HTMLDivElement>();
    function showTask(taskTid: number) {
      const task = makeTaskState(taskTid);
      const messages: DisplayMessage[] = [
        { id: `task-${taskTid}-row`, type: "user", content: [], seq: 0 },
      ];
      roots.render(
        withTaskLinks(
          <MessageList
            containerRef={containerRef}
            taskTid={taskTid}
            taskUuid={task.uuid}
            messages={messages}
            replacementEvents={new Map()}
            isProcessing={false}
            bandStatus=""
          />,
          { tasks: new Map([[task.uuid, { ...task, messages }]]) },
        ),
        root,
      );
      return root.querySelector(".message.user-message")!;
    }
    return { intersections, containerRef, showTask };
  }

  it("observes a row within the list and forces it on a near delivery", () => {
    const { intersections, containerRef, showTask } = mountList();
    const row = showTask(1);
    expect(intersections.observers).toHaveLength(2);
    for (const observer of intersections.observers) {
      expect(observer.options.root).toBe(containerRef.current);
      expect(observer.targets.has(row)).toBe(true);
    }

    expect(row.hasAttribute("data-forced")).toBe(false);
    intersections.deliverByRootMargin("150% 0px", row, true);
    expect(row.hasAttribute("data-forced")).toBe(true);
  });

  it("replaces the observed rows when switching tasks", () => {
    const { intersections, showTask } = mountList();
    const previous = showTask(1);
    expect(intersections.has(previous)).toBe(true);
    const current = showTask(2);

    expect(previous.isConnected).toBe(false);
    for (const observer of intersections.observers) {
      expect(observer.targets.has(previous)).toBe(false);
      expect(observer.targets.has(current)).toBe(true);
    }
    expect(current.hasAttribute("data-forced")).toBe(false);
    intersections.deliverByRootMargin("150% 0px", current, true);
    expect(current.hasAttribute("data-forced")).toBe(true);
  });
});

describe("MessageList task status", () => {
  const path = "/tasks/1/STATUS.md";

  function mount(props: Partial<TestMessageListProps> = {}) {
    const root = roots.create();
    const openInFileViewer = vi.fn();
    return {
      root,
      openInFileViewer,
      frame: () => root.querySelector('[data-testid="task-status"]'),
      show: (statusFile: TaskStatusFile | null) =>
        act(() => {
          roots.render(
            <LocalFileContext.Provider
              value={{
                tid: 1,
                baseDir: "/workspace",
                ancestorPaths: [],
                openInFileViewer,
              }}
            >
              <MessageListWithTaskLinks
                taskTid={1}
                messages={[]}
                blocks={new Map()}
                replacementEvents={new Map()}
                isProcessing={false}
                bandStatus=""
                {...props}
                statusFile={statusFile}
              />
            </LocalFileContext.Provider>,
            root,
          );
        }),
    };
  }

  it("places the status between the condition wait and subtask footer", async () => {
    const { root, show } = mount({
      conditionWait: {
        description: "Ready marker",
        command: "test -e ready",
        interval_seconds: 300,
        started_at: 1,
        blocking: false,
        check_count: 0,
        consecutive_errors: 0,
      },
      subtaskEnd: { parentTid: 2, failed: false },
    });
    await show({ path, text: "Ready for review.", problem: null });
    const frames = root.querySelectorAll(
      '[data-testid="condition-wait"], [data-testid="task-status"], [data-testid="subtask-finished-footer"]',
    );
    expect(
      Array.from(frames, (frame) => frame.getAttribute("data-testid")),
    ).toEqual(["condition-wait", "task-status", "subtask-finished-footer"]);
  });

  it("renders Markdown with task chips and files relative to the session cwd", async () => {
    const { frame, show, openInFileViewer } = mount();
    await show({
      path,
      text: "## Checks\n\nSee [1](/task/1) and [report](./report.txt).",
      problem: null,
    });
    const status = frame();
    expect(status?.querySelector(".markdown h2")?.textContent).toBe("Checks");
    expect(
      status
        ?.querySelector('.markdown a[data-testid="markdown-task-reference"]')
        ?.getAttribute("href"),
    ).toBe("/task/1");
    expect(
      status?.querySelector(".markdown a.local-file-link-label")?.textContent,
    ).toBe("report");
    await act(() => {
      status!
        .querySelector<HTMLButtonElement>(
          '.markdown button[aria-label="Open /workspace/report.txt in the file viewer"]',
        )!
        .click();
    });
    expect(openInFileViewer).toHaveBeenCalledExactlyOnceWith(
      "/workspace/report.txt",
    );
  });

  it("shows a notice when the file cannot be rendered", async () => {
    const { frame, show } = mount();
    await show({ path, text: null, problem: "is not valid UTF-8" });
    expect(frame()?.textContent).toMatch(
      /STATUS\.md is not shown:.*is not valid UTF-8/,
    );
    expect(frame()?.querySelector(".markdown")).toBeNull();
  });

  it("updates the existing frame and removes it when the file disappears", async () => {
    const { frame, show } = mount();
    await show({ path, text: "First update", problem: null });
    const initial = frame();
    expect(initial?.querySelector(".markdown p")?.textContent).toBe(
      "First update",
    );

    await show({ path, text: "Second update", problem: null });
    expect(frame()).toBe(initial);
    expect(frame()?.querySelector(".markdown p")?.textContent).toBe(
      "Second update",
    );

    await show(null);
    expect(frame()).toBeNull();
  });
});

describe("MessageList top-edge badges", () => {
  afterEach(() => vi.unstubAllGlobals());

  function renderMessages(
    messages: DisplayMessage[],
    props: Partial<TestMessageListProps> = {},
  ) {
    const root = roots.create();
    roots.render(
      <MessageListWithTaskLinks
        taskTid={1}
        messages={messages}
        blocks={new Map()}
        replacementEvents={new Map()}
        isProcessing={false}
        bandStatus=""
        {...props}
      />,
      root,
    );
    return root;
  }

  const steering: DisplayMessage = {
    id: "steering",
    type: "user",
    isSteering: true,
    content: [{ type: "text", text: "Please continue." }],
  };

  it("renders the steering badge immediately before the user message", () => {
    const root = renderMessages([steering]);
    const badge = root.querySelector(
      ".message-wrapper > .message-meta > .meta-badge.steering",
    )!;
    const message = root.querySelector(
      ".message.user-message.steering-message",
    )!;

    expect(badge.textContent).toBe("steering");
    expect(message.previousElementSibling).toBe(badge.parentElement);
    expect(message.querySelector(".meta-badge")).toBeNull();
  });

  it("renders one ordered row of kind badges for a multipart meta message", () => {
    const metaKinds = ["plugins.recommendations", "agents_md.instructions"];
    const root = renderMessages([
      {
        id: "multipart",
        type: "user",
        isMeta: true,
        metaKinds,
        content: [
          { type: "text", text: "Plugin recommendations" },
          { type: "text", text: "Agent instructions" },
        ],
      },
    ]);
    const wrapper = root.querySelector(".message-wrapper")!;

    expect(wrapper.querySelectorAll(".message-meta")).toHaveLength(1);
    expect(
      Array.from(
        wrapper.querySelectorAll(":scope > .message-meta > .meta-badge"),
        (badge) => badge.textContent,
      ),
    ).toEqual(metaKinds);
    expect(wrapper.querySelector(".message .meta-badge")).toBeNull();
  });

  it.each([
    ["parent_agent", "parent agent"],
    ["peer", "peer"],
    ["coordinator", "coordinator"],
    ["task-notification", "task notification"],
    ["subagent", "subagent"],
    ["future-origin", "future-origin"],
  ])("renders the native origin badge for %s", (nativeOrigin, label) => {
    const root = renderMessages([
      {
        id: "native-user",
        type: "user",
        isMeta: nativeOrigin === "coordinator",
        isSynthetic:
          nativeOrigin !== "parent_agent" && nativeOrigin !== "coordinator",
        nativeOrigin,
        content: [{ type: "text", text: "Continue the task." }],
      },
    ]);
    expect(
      Array.from(
        root.querySelectorAll(".meta-badge"),
        (badge) => badge.textContent,
      ),
    ).toEqual([label]);
  });

  it.each([
    { kinds: ["task-notification"] },
    { kinds: ["task notification"] },
    { kinds: ["task-notification", "task notification"] },
  ])("collapses origin aliases in meta kinds $kinds", ({ kinds }) => {
    const root = renderMessages([
      {
        id: "notification",
        type: "user",
        isMeta: true,
        metaKinds: [...kinds, "agents_md.instructions"],
        nativeOrigin: "task-notification",
        content: [{ type: "text", text: "The child task finished." }],
      },
    ]);
    expect(
      Array.from(
        root.querySelectorAll(".meta-badge"),
        (badge) => badge.textContent,
      ),
    ).toEqual(["agents_md.instructions", "task notification"]);
  });

  it.each([
    { isMeta: false, label: "synthetic" },
    { isMeta: true, label: "meta" },
  ])(
    "keeps the generic $label badge for an empty origin",
    ({ isMeta, label }) => {
      const root = renderMessages([
        {
          id: "native-user",
          type: "user",
          isMeta,
          isSynthetic: !isMeta,
          nativeOrigin: "",
          content: [{ type: "text", text: "Continue the task." }],
        },
      ]);
      expect(
        Array.from(
          root.querySelectorAll(".meta-badge"),
          (badge) => badge.textContent,
        ),
      ).toEqual([label]);
    },
  );

  it("renders one ordered row of badges for an assistant message", () => {
    const root = renderMessages([
      {
        id: "assistant",
        type: "assistant",
        content: [],
        isSidechain: true,
        model: "<synthetic>",
        retracted: true,
      },
    ]);
    const wrapper = root.querySelector(".message-wrapper")!;

    expect(wrapper.querySelectorAll(".message-meta")).toHaveLength(1);
    expect(
      Array.from(
        wrapper.querySelectorAll(":scope > .message-meta > .meta-badge"),
        (badge) => badge.textContent,
      ),
    ).toEqual(["sub-agent", "synthetic", "retracted"]);
    expect(wrapper.querySelector(".assistant-message .meta-badge")).toBeNull();
  });

  it.each([
    [
      "template",
      {
        label: "Session start",
        vars: { task_description: "A task" },
        bodyVar: "task_description",
      },
    ],
    ["nudge", { label: "Nudge", severity: "info" }],
  ] as const)("omits badges for a CyDo %s message", (_, meta) => {
    const root = renderMessages([
      {
        id: "framed",
        type: "user",
        content: steering.content,
        isMeta: true,
        cydoMetas: [meta],
      },
    ]);

    expect(root.textContent).toContain(meta.label);
    expect(root.querySelector(".meta-badge")).toBeNull();
  });

  it("renders only the native origin badge on a CyDo-styled user row", () => {
    const root = renderMessages([
      {
        ...steering,
        isMeta: true,
        metaKinds: ["agents_md.instructions"],
        isSynthetic: true,
        cydoMetas: [{ label: "Nudge", severity: "info" }],
        nativeOrigin: "parent_agent",
      },
    ]);
    expect(root.textContent).toContain("Nudge");
    expect(
      Array.from(
        root.querySelectorAll(".meta-badge"),
        (badge) => badge.textContent,
      ),
    ).toEqual(["parent agent"]);
  });

  it("omits the badge row for a plain message", () => {
    const root = renderMessages([
      { id: "plain", type: "user", content: steering.content },
    ]);

    expect(root.querySelector(".message.user-message")).not.toBeNull();
    expect(root.querySelector(".message-meta")).toBeNull();
  });

  it("hides badges in source view and restores them when returning to the message", async () => {
    const root = renderMessages([
      { ...steering, rawSource: { type: "item/started" } },
    ]);
    const sourceButton = root.querySelector<HTMLButtonElement>(
      '[title="View source"]',
    )!;

    expect(root.querySelector(".meta-badge.steering")).not.toBeNull();
    await act(() => {
      sourceButton.click();
    });
    expect(root.querySelector(".source-view")).not.toBeNull();
    expect(root.querySelector(".message-meta")).toBeNull();

    await act(() => {
      sourceButton.click();
    });
    expect(root.querySelector(".meta-badge.steering")).not.toBeNull();
  });

  it("hides badges while editing a message", async () => {
    const root = renderMessages([{ ...steering, uuid: "steering-uuid" }], {
      historyOperations: { fork: {}, undo: {} },
      onEditMessage: vi.fn(),
    });

    expect(root.querySelector(".meta-badge.steering")).not.toBeNull();
    await act(() => {
      root.querySelector<HTMLButtonElement>('[title="Edit message"]')!.click();
    });
    expect(root.querySelector(".message.editing textarea")).not.toBeNull();
    expect(root.querySelector(".message-meta")).toBeNull();
  });

  it("renders nested assistant badges at the top edge with or without source", () => {
    vi.stubGlobal(
      "ResizeObserver",
      class {
        observe() {}
        unobserve() {}
        disconnect() {}
      },
    );

    const child: DisplayMessage = {
      id: "with-source",
      type: "assistant",
      content: [],
      isSidechain: true,
      parentToolUseId: "task-tool",
      rawSource: { type: "item/started" },
    };
    const root = renderMessages(
      [
        {
          id: "assistant",
          type: "assistant",
          content: [],
          blockIds: ["task-tool"],
        },
        child,
        { ...child, id: "without-source", rawSource: undefined },
      ],
      {
        blocks: new Map([
          [
            "task-tool",
            {
              itemId: "task-tool",
              type: "tool_use",
              name: "Task",
              text: "",
              input: {},
              completed: true,
              creationOrder: 0,
            },
          ],
        ]),
      },
    );
    const wrappers = root.querySelectorAll(
      ".sub-agent-messages .message-wrapper",
    );

    expect(wrappers).toHaveLength(2);
    for (const wrapper of wrappers) {
      expect(
        wrapper.querySelector(
          ":scope > .message-meta + .message.assistant-message",
        ),
      ).not.toBeNull();
      const badges = wrapper.querySelectorAll(".meta-badge");
      expect(badges).toHaveLength(1);
      expect(
        badges.item(0).matches(".message-meta > .meta-badge.sidechain"),
      ).toBe(true);
      expect(badges.item(0).textContent).toBe("sub-agent");
    }
    expect(
      wrappers.item(0).querySelector(".message-actions .view-source-btn"),
    ).not.toBeNull();
    expect(wrappers.item(1).querySelector(".message-actions")).toBeNull();
  });
});

it.each([
  { inputState: "stopped", state: "queued", label: "Starting…" },
  { inputState: "starting", state: "queued", label: "Starting…" },
  { inputState: "busy", state: "queued", label: "Queued" },
  { inputState: "ready", state: "sending", label: "Sending…" },
] as const)(
  "shows $label in message metadata for a $state outbox item when input is $inputState",
  ({ inputState, state, label }) => {
    const root = roots.create();
    roots.render(
      nestedTranscript({
        ...makeTaskState(7),
        inputState,
        outbox: [{ id: "sealed", text: "Review the plan", images: [], state }],
      }),
      root,
    );

    const row = root.querySelector(".user-message");
    expect(row?.textContent).toBe("Review the plan");
    expect(
      row?.previousElementSibling?.querySelector(
        ".message-meta > .meta-badge.pending",
      )?.textContent,
    ).toBe(label);
  },
);

it("renders local sealing text without the outbox status badge", () => {
  const root = roots.create();
  roots.render(
    nestedTranscript({
      ...makeTaskState(7),
      inputState: "ready",
      pendingSeals: [
        {
          id: "local-seal",
          text: "Review the plan",
          images: [],
        },
      ],
    }),
    root,
  );

  expect(root.querySelector(".user-message")?.textContent).toBe(
    "Review the plan",
  );
  expect(root.querySelector(".message-meta > .meta-badge.pending")).toBeNull();
});

it("hides an outbox row when history arrives with its browser nonce", () => {
  const root = roots.create();
  const id = "sealed";
  const text = "Review the plan";
  const pending: TaskState = {
    ...makeTaskState(7),
    inputState: "ready",
    outbox: [{ id, text, images: [], state: "sending" }],
  };
  roots.render(nestedTranscript(pending), root);
  expect(
    root.querySelector(".message-meta > .meta-badge.pending")?.textContent,
  ).toBe("Sending…");

  const history = reduceMessage(
    pending,
    {
      type: "item/started",
      item_type: "user_message",
      item_id: "agent-user-message",
      browser_nonce: id,
      content: [{ type: "text", text }],
    },
    1,
    undefined,
    { base: null },
  );
  roots.render(nestedTranscript(history), root);

  const rows = root.querySelectorAll(".user-message");
  expect(rows).toHaveLength(1);
  expect(rows[0]?.textContent).toBe(text);
  expect(root.querySelector(".message-meta > .meta-badge.pending")).toBeNull();
});

it.each(["hi", ""])("renders an outbox attachment with text %j", (text) => {
  const root = roots.create();
  roots.render(
    <DevModeContext.Provider value={true}>
      {nestedTranscript({
        ...makeTaskState(7),
        outbox: [
          {
            id: "pending-photo",
            text,
            images: [{ id: "x", name: "photo.png", media_type: "image/png" }],
            state: "queued",
          },
        ],
      })}
    </DevModeContext.Provider>,
    root,
  );

  const photo = root.querySelector('.user-message img[alt="photo.png"]');
  expect(photo?.getAttribute("src")).toBe(
    `${serverEndpoints.draftImage}?tid=7&id=x`,
  );
  expect(root.querySelector(".unknown-block")).toBeNull();
});

describe("MessageList sub-task end footer", () => {
  it.each([
    {
      tasks: new Map([
        [
          "42",
          {
            ...makeTaskState(42),
            title: "Review the task-link changes across all message surfaces",
            isProcessing: true,
          },
        ],
      ]),
      title: "Review the task-link changes across all message surfaces",
      status: "Running",
    },
    {
      tasks: new Map<string, TaskState>(),
      title: "Task #42",
      status: "",
    },
  ])("links back to $title", ({ tasks, title, status }) => {
    const root = document.createElement("div");
    const task = makeTaskState(43);
    root.innerHTML = renderToString(
      withTaskLinks(
        <MessageList
          containerRef={createRef()}
          taskTid={43}
          messages={[]}
          replacementEvents={new Map()}
          taskUuid={task.uuid}
          isProcessing={false}
          bandStatus=""
          subtaskEnd={{ parentTid: 42, failed: false }}
        />,
        {
          tasks: new Map([...tasks, [task.uuid, task]]),
          getTaskHref: (id) => `/workspace/tasks/${id}`,
        },
      ),
    );

    const footer = root.querySelector(
      '[data-testid="subtask-finished-footer"]',
    );
    const parent = footer?.querySelector(
      'a.task-link-chip[data-testid="subtask-end-parent"]',
    );
    expect(parent?.previousSibling?.textContent?.trim()).toBe("Back to");
    expect(parent?.getAttribute("href")).toBe("/workspace/tasks/42");
    expect(parent?.querySelector(".task-link-title")?.textContent).toBe(title);
    expect(parent?.querySelector(".task-link-status")?.textContent ?? "").toBe(
      status,
    );
  });
});

describe("MessageList history editing", () => {
  it.each(["message", "raw event"] as const)(
    "gates edit controls independently for %s",
    async (editing) => {
      const root = document.createElement("div");
      const rawEvent = { type: "user", rawText: "original history entry" };
      const response = heldResponse(Response.json(rawEvent));
      const fetchRaw = vi
        .spyOn(globalThis, "fetch")
        .mockReturnValue(response.pending);
      try {
        await act(() => {
          render(
            <MessageListWithTaskLinks
              taskTid={1}
              messages={[
                {
                  id: "user",
                  type: "user",
                  uuid: "user-uuid",
                  seq: 7,
                  content: [{ type: "text", text: "hello" }],
                  rawSource: { type: "item/started" },
                },
              ]}
              replacementEvents={new Map()}
              blocks={new Map()}
              isProcessing={false}
              bandStatus=""
              onEditMessage={editing === "message" ? vi.fn() : undefined}
              onEditRawEvent={editing === "raw event" ? vi.fn() : undefined}
            />,
            root,
          );
        });
        expect
          .soft(root.querySelector('[title="Edit message"]') !== null)
          .toBe(editing === "message");

        await act(() => {
          root
            .querySelector<HTMLButtonElement>('[title="View source"]')!
            .click();
        });
        await act(() => {
          root.querySelector<HTMLElement>(".source-event-header")!.click();
        });
        await response.deliver();
        await act(() => {
          [...root.querySelectorAll("button")]
            .find((button) => button.textContent === "Raw")!
            .click();
        });
        await actPoll({
          description: "the editable raw event",
          ready: () =>
            root
              .querySelector(".source-view pre")
              ?.textContent.includes(rawEvent.rawText) === true,
        });
        expect(root.querySelector('[title="Edit raw event"]') !== null).toBe(
          editing === "raw event",
        );
      } finally {
        await act(() => {
          render(null, root);
        });
        fetchRaw.mockRestore();
      }
    },
  );
});

describe("MessageList parse-error rendering", () => {
  it("gives a multipart user message one wrapper and action/source owner", () => {
    const message: DisplayMessage = {
      id: "multipart-user",
      type: "user",
      content: [
        { type: "text", text: "first entry" },
        { type: "text", text: "second entry" },
      ],
      rawSource: { type: "user" },
      uuid: "user-uuid",
    };
    const html = renderToString(
      <MessageListWithTaskLinks
        taskTid={1}
        messages={[message]}
        replacementEvents={new Map()}
        blocks={new Map()}
        isProcessing={false}
        bandStatus=""
        onFork={() => {}}
        onUndo={() => {}}
      />,
    );

    expect(html.match(/class="message-wrapper/g)).toHaveLength(1);
    expect(html.match(/class="message-actions"/g)).toHaveLength(1);
    expect(html.match(/view-source-btn/g)).toHaveLength(1);
    expect(html.match(/class="message user-message(?:[^"]*)"/g)).toHaveLength(
      1,
    );
    expect(html.match(/class="user-content-item"/g)).toHaveLength(2);
  });

  it("renders nested multipart users as the same sequence of child boxes", () => {
    const html = renderToString(
      <MessageListWithTaskLinks
        taskTid={1}
        messages={[
          {
            id: "assistant",
            type: "assistant",
            content: [],
            blockIds: ["task-tool"],
          },
          {
            id: "nested-user",
            type: "user",
            parentToolUseId: "task-tool",
            content: [
              { type: "text", text: "nested first" },
              { type: "text", text: "nested second" },
            ],
          },
        ]}
        replacementEvents={new Map()}
        blocks={
          new Map([
            [
              "task-tool",
              {
                itemId: "task-tool",
                type: "tool_use" as const,
                name: "Task",
                text: "",
                input: {},
                completed: true,
                creationOrder: 0,
              },
            ],
          ])
        }
        isProcessing={false}
        bandStatus=""
      />,
    );

    expect(html).toContain("sub-agent-messages");
    expect(html.match(/class="message user-message(?:[^"]*)"/g)).toHaveLength(
      1,
    );
    expect(html.match(/class="user-content-item"/g)).toHaveLength(2);
    expect(html.indexOf("nested first")).toBeLessThan(
      html.indexOf("nested second"),
    );
  });

  it("puts user undo before the message and fork after it", () => {
    const user: DisplayMessage = { id: "u", type: "user", content: [], seq: 7 };
    const replacementEvents: Map<number, AgnosticEvent> = new Map([
      [
        7,
        {
          type: "item/started",
          item_type: "user_message",
          item_id: "",
          history_boundary: { anchor: "anchor", kind: "user" },
        },
      ],
    ]);
    const html = renderToString(
      <MessageListWithTaskLinks
        taskTid={1}
        messages={[user]}
        replacementEvents={replacementEvents}
        historyOperations={{
          fork: { first_user: "jsonl" },
          undo: { first_user: "jsonl" },
        }}
        blocks={new Map()}
        isProcessing={false}
        bandStatus=""
        onFork={() => {}}
        onUndo={() => {}}
      />,
    );
    const bottomRow = html.indexOf("message-actions-bottom");
    expect(bottomRow).toBeGreaterThan(0);
    expect(html.slice(0, bottomRow)).toContain("undo-btn");
    expect(html.slice(bottomRow)).toContain("fork-btn");
    expect(html.slice(bottomRow)).not.toContain("undo-btn");
    expect(html).toContain(
      'title="Undo this message and later history, restoring its prompt to the composer"',
    );
    expect(html).toContain(
      'aria-label="Undo this message and later history, restoring its prompt to the composer"',
    );
    expect(html).toContain('<svg xmlns="http://www.w3.org/2000/svg"');
    const noIdentity = renderToString(
      <MessageListWithTaskLinks
        taskTid={1}
        messages={[user]}
        replacementEvents={new Map()}
        blocks={new Map()}
        isProcessing={false}
        bandStatus=""
        onUndo={() => {}}
      />,
    );
    expect(noIdentity).not.toContain("undo-btn");
  });

  const renderAssistantWithActions = (
    checkpointUuid?: string,
    retracted = false,
  ) =>
    renderToString(
      <MessageListWithTaskLinks
        taskTid={1}
        messages={[
          { id: "a", type: "assistant", content: [], seq: 9, retracted },
        ]}
        replacementEvents={
          new Map([
            [
              9,
              {
                type: "turn/stop",
                history_boundary: {
                  anchor: "line:9",
                  kind: "agent_turn",
                  checkpoint_uuid: checkpointUuid,
                },
              },
            ],
          ])
        }
        historyOperations={{
          fork: { agent_turn: "jsonl" },
          undo: { agent_turn: "jsonl" },
        }}
        blocks={new Map()}
        isProcessing={false}
        bandStatus=""
        onFork={() => {}}
        onUndo={() => {}}
      />,
    );

  it("puts assistant undo before the response and fork after it", () => {
    const html = renderAssistantWithActions();
    const bottomRow = html.indexOf("message-actions-bottom");
    expect(bottomRow).toBeGreaterThan(0);
    expect(html.slice(0, bottomRow)).toContain("undo-btn");
    expect(html.slice(bottomRow)).toContain("fork-btn");
    expect(html.slice(bottomRow)).not.toContain("undo-btn");
    expect(html).toContain('title="Fork session after this point"');
    expect(html).toContain(
      'title="Undo this response and later history, retaining its prompt"',
    );
    expect(html).toContain(
      'aria-label="Undo this response and later history, retaining its prompt"',
    );
    const checkpoint = renderAssistantWithActions("checkpoint");
    expect(checkpoint).toContain(
      'title="Undo this response and later history, retaining its prompt (file checkpoint available)"',
    );
    expect(checkpoint).toContain(
      'aria-label="Undo this response and later history, retaining its prompt (file checkpoint available)"',
    );
  });

  it("hides fork and undo on a withdrawn assistant response with a boundary", () => {
    const available = renderAssistantWithActions();
    expect(available).toContain('title="Fork session after this point"');
    expect(available).toContain(
      'title="Undo this response and later history, retaining its prompt"',
    );
    const withdrawn = renderAssistantWithActions(undefined, true);
    expect(withdrawn).toContain("retracted-message");
    expect(withdrawn).not.toContain('title="Fork session after this point"');
    expect(withdrawn).not.toContain(
      'title="Undo this response and later history, retaining its prompt"',
    );
  });

  it("uses checkpoint-specific user undo labels and icon only at checkpoints", () => {
    const message: DisplayMessage = {
      id: "u",
      type: "user",
      content: [],
      seq: 1,
    };
    const render = (checkpoint_uuid?: string) =>
      renderToString(
        <MessageListWithTaskLinks
          taskTid={1}
          messages={[message]}
          replacementEvents={
            new Map([
              [
                1,
                {
                  type: "item/started",
                  item_type: "user_message",
                  item_id: "",
                  history_boundary: {
                    anchor: "anchor",
                    kind: "user",
                    checkpoint_uuid,
                  },
                },
              ],
            ])
          }
          historyOperations={{ fork: {}, undo: { first_user: "jsonl" } }}
          blocks={new Map()}
          isProcessing={false}
          bandStatus=""
          onUndo={() => {}}
        />,
      );

    const regular = render();
    expect(regular).toContain(
      'title="Undo this message and later history, restoring its prompt to the composer"',
    );
    expect(regular).toContain(
      'aria-label="Undo this message and later history, restoring its prompt to the composer"',
    );
    expect(regular).toContain(undoIcon.trim());
    expect(regular).not.toContain(undoFileRevertIcon.trim());
    const checkpoint = render("checkpoint");
    expect(checkpoint).toContain(
      'title="Undo this message and later history, restoring its prompt to the composer (file checkpoint available)"',
    );
    expect(checkpoint).toContain(
      'aria-label="Undo this message and later history, restoring its prompt to the composer (file checkpoint available)"',
    );
    expect(checkpoint).toContain(undoFileRevertIcon.trim());
  });

  it("keeps fork and undo policy entries independent", () => {
    const message: DisplayMessage = {
      id: "u",
      type: "user",
      content: [],
      seq: 1,
    };
    const replacementEvents = new Map<number, AgnosticEvent>([
      [
        1,
        {
          type: "item/started",
          item_type: "user_message",
          item_id: "",
          history_boundary: { anchor: "a", kind: "user" },
        },
      ],
    ]);
    const render = (
      historyOperations: {
        fork: { first_user?: "jsonl"; user?: "jsonl" };
        undo: { first_user?: "jsonl"; user?: "jsonl" };
      },
      userBeforeWindow?: boolean,
    ) =>
      renderToString(
        <MessageListWithTaskLinks
          taskTid={1}
          messages={[message]}
          replacementEvents={replacementEvents}
          userBeforeWindow={userBeforeWindow}
          historyOperations={historyOperations}
          blocks={new Map()}
          isProcessing={false}
          bandStatus=""
          onFork={() => {}}
          onUndo={() => {}}
        />,
      );
    expect(render({ fork: { first_user: "jsonl" }, undo: {} })).toContain(
      "fork-btn",
    );
    expect(render({ fork: { first_user: "jsonl" }, undo: {} })).not.toContain(
      "undo-btn",
    );
    expect(render({ fork: {}, undo: { first_user: "jsonl" } })).toContain(
      "undo-btn",
    );
    expect(render({ fork: {}, undo: { first_user: "jsonl" } })).not.toContain(
      "fork-btn",
    );
    const operations = {
      fork: { first_user: "jsonl" },
      undo: { user: "jsonl" },
    } as const;
    const full = render(operations, false);
    expect(full).toContain("fork-btn");
    expect(full).not.toContain("undo-btn");
    const windowed = render(operations, true);
    expect(windowed).toContain("undo-btn");
    expect(windowed).not.toContain("fork-btn");
  });

  it.each([
    { firstHasAnchor: true, firstIsMeta: false },
    { firstHasAnchor: false, firstIsMeta: false },
    { firstHasAnchor: false, firstIsMeta: true },
  ])(
    "classifies first-user actions with anchor=$firstHasAnchor and meta=$firstIsMeta",
    ({ firstHasAnchor, firstIsMeta }) => {
      const messages: DisplayMessage[] = [
        {
          id: "u1",
          type: "user",
          content: [{ type: "text", text: "opening message" }],
          seq: 1,
          isMeta: firstIsMeta,
        },
        {
          id: "u2",
          type: "user",
          content: [{ type: "text", text: "selected prompt" }],
          seq: 2,
        },
        {
          id: "u3",
          type: "user",
          content: [{ type: "text", text: "later prompt" }],
          seq: 3,
        },
      ];
      const userStarted = (anchor: string): AgnosticEvent => ({
        type: "item/started",
        item_type: "user_message",
        item_id: "",
        history_boundary: { anchor, kind: "user" },
      });
      const root = document.createElement("div");
      root.innerHTML = renderToString(
        <MessageListWithTaskLinks
          taskTid={1}
          messages={messages}
          replacementEvents={
            new Map([
              ...(firstHasAnchor ? [[1, userStarted("a1")] as const] : []),
              [2, userStarted("a2")],
              [3, userStarted("a3")],
            ])
          }
          historyOperations={{
            fork: { first_user: "jsonl", user: "jsonl" },
            undo: { user: "jsonl" },
          }}
          blocks={new Map()}
          isProcessing={false}
          bandStatus=""
          onFork={() => {}}
          onUndo={() => {}}
        />,
      );
      const wrappers = [...root.querySelectorAll(".message-wrapper")];
      expect(
        wrappers.map((wrapper) => [
          wrapper.querySelectorAll(".fork-btn").length,
          wrapper.querySelectorAll(".undo-btn").length,
        ]),
      ).toEqual([
        [firstHasAnchor ? 1 : 0, 0],
        [1, firstIsMeta ? 0 : 1],
        [1, 1],
      ]);
    },
  );

  it("withholds a Codex fork at the first anchored prompt", () => {
    const anchors = ["before:first", "before:later"];
    const messages: DisplayMessage[] = anchors.map((anchor, index) => ({
      id: anchor,
      type: "user",
      content: [{ type: "text", text: anchor }],
      seq: index + 1,
    }));
    const replacementEvents = new Map<number, AgnosticEvent>(
      anchors.map((anchor, index) => [
        index + 1,
        {
          type: "item/started",
          item_id: anchor,
          item_type: "user_message",
          history_boundary: { anchor, kind: "user" },
        },
      ]),
    );
    const root = document.createElement("div");
    root.innerHTML = renderToString(
      <MessageListWithTaskLinks
        taskTid={1}
        messages={messages}
        replacementEvents={replacementEvents}
        historyOperations={{ fork: { user: "codex_native" }, undo: {} }}
        blocks={new Map()}
        isProcessing={false}
        bandStatus=""
        onFork={() => {}}
      />,
    );

    const [first, later] = root.querySelectorAll(".message-wrapper");
    expect(first?.querySelectorAll(".fork-btn")).toHaveLength(0);
    expect(later?.querySelectorAll(".fork-btn")).toHaveLength(1);
    expect(
      later?.querySelector(".fork-btn")?.getAttribute("data-fork-anchor"),
    ).toBe(anchors[1]);
  });

  it("renders undo without fork or checkpoint for a provisional user boundary", () => {
    const message: DisplayMessage = {
      id: "queued",
      type: "user",
      content: [],
      seq: 12,
      pending: true,
    };
    const html = renderToString(
      <MessageListWithTaskLinks
        taskTid={1}
        messages={[message]}
        replacementEvents={
          new Map([
            [
              12,
              {
                type: "item/started",
                item_type: "user_message",
                item_id: "enqueue-12",
                pending: true,
                history_boundary: {
                  anchor: "enqueue-12",
                  kind: "provisional_user",
                },
              },
            ],
          ])
        }
        historyOperations={{ fork: {}, undo: { provisional_user: "jsonl" } }}
        blocks={new Map()}
        isProcessing={false}
        bandStatus=""
        onFork={() => {}}
        onUndo={() => {}}
      />,
    );
    expect(html).toContain("undo-btn");
    expect(html).not.toContain("fork-btn");
    expect(html).not.toContain('d="M11 3h3v3"');
  });

  it("does not render actions for a nested boundary-looking message", () => {
    const nested: DisplayMessage = {
      id: "nested",
      type: "user",
      content: [],
      seq: 1,
      parentToolUseId: "tool",
    };
    const html = renderToString(
      <MessageListWithTaskLinks
        taskTid={1}
        messages={[nested]}
        replacementEvents={
          new Map([
            [
              1,
              {
                type: "item/started",
                item_type: "user_message",
                item_id: "",
                history_boundary: { anchor: "a", kind: "user" },
              },
            ],
          ])
        }
        historyOperations={{ fork: { user: "jsonl" }, undo: { user: "jsonl" } }}
        blocks={new Map()}
        isProcessing={false}
        bandStatus=""
        onFork={() => {}}
        onUndo={() => {}}
      />,
    );
    expect(html).not.toContain("undo-btn");
    expect(html).not.toContain("fork-btn");
  });

  it("shows parse_error system messages in normal mode", () => {
    const parseError: DisplayMessage = {
      id: "msg-1",
      type: "system",
      subtype: "parse_error",
      content: [
        {
          type: "text",
          text: 'Unknown message type: future_protocol\n{"type":"future_protocol"}',
        },
      ],
    };

    const html = renderToString(
      <MessageListWithTaskLinks
        taskTid={1}
        messages={[parseError]}
        blocks={new Map()}
        replacementEvents={new Map()}
        isProcessing={false}
        bandStatus=""
      />,
    );

    expect(html).toContain("Unknown message type: future_protocol");
    expect(html).toContain("<summary>Details</summary>");
  });

  it("hides unrecognized agent data outside dev mode", () => {
    const headline =
      "Unrecognized agent data: unknown system subtype: future_system";
    const parseError: DisplayMessage = {
      id: "msg-1",
      type: "system",
      subtype: "parse_error",
      content: [
        {
          type: "text",
          text: headline,
        },
      ],
    };

    const normalHtml = renderToString(
      <DevModeContext.Provider value={false}>
        <MessageListWithTaskLinks
          taskTid={1}
          messages={[parseError]}
          blocks={new Map()}
          replacementEvents={new Map()}
          isProcessing={false}
          bandStatus=""
        />
      </DevModeContext.Provider>,
    );
    const devHtml = renderToString(
      <DevModeContext.Provider value={true}>
        <MessageListWithTaskLinks
          taskTid={1}
          messages={[parseError]}
          blocks={new Map()}
          replacementEvents={new Map()}
          isProcessing={false}
          bandStatus=""
        />
      </DevModeContext.Provider>,
    );

    expect(normalHtml).not.toContain(headline);
    expect(devHtml).toContain(headline);
  });
});

describe("MessageList metadata rendering", () => {
  const metadata: DisplayMessage = {
    id: "metadata-1",
    type: "system",
    subtype: "metadata",
    content: [],
    rawSource: { type: "session/metadata", model: "gpt-5.6-sol" },
  };

  it("omits metadata records entirely outside dev mode", () => {
    const html = renderToString(
      <DevModeContext.Provider value={false}>
        <MessageListWithTaskLinks
          taskTid={1}
          messages={[metadata]}
          blocks={new Map()}
          replacementEvents={new Map()}
          isProcessing={false}
          bandStatus=""
        />
      </DevModeContext.Provider>,
    );

    expect(html).not.toContain("msg-metadata-1");
    expect(html).not.toContain("view-source-btn");
    expect(html).not.toContain("Session metadata");
  });

  it("renders metadata records with their source viewer in dev mode", () => {
    const html = renderToString(
      <DevModeContext.Provider value={true}>
        <MessageListWithTaskLinks
          taskTid={1}
          messages={[metadata]}
          blocks={new Map()}
          replacementEvents={new Map()}
          isProcessing={false}
          bandStatus=""
        />
      </DevModeContext.Provider>,
    );

    expect(html).toContain("msg-metadata-1");
    expect(html).toContain("Session metadata");
    expect(html).toContain("view-source-btn");
  });
});

describe("MessageList task diagnostics", () => {
  it("renders equivalent top-level and in-turn diagnostics with the shared view", () => {
    const payload = {
      severity: "warning" as const,
      subject: "Agent error (retrying)",
      body: "Try **again** shortly.",
    };
    const html = renderToString(
      <MessageListWithTaskLinks
        taskTid={1}
        messages={[
          {
            id: "top-level-diagnostic",
            type: "diagnostic",
            content: [{ type: "text", text: payload.body }],
            diagnostic: {
              severity: payload.severity,
              subject: payload.subject,
            },
          },
          {
            id: "assistant-diagnostic",
            type: "assistant",
            content: [],
            blockIds: ["in-turn-diagnostic"],
            streaming: false,
            nextCreationOrder: 1,
          },
        ]}
        blocks={
          new Map([
            [
              "in-turn-diagnostic",
              {
                itemId: "in-turn-diagnostic",
                type: "diagnostic" as const,
                severity: payload.severity,
                subject: payload.subject,
                text: payload.body,
                completed: true,
                creationOrder: 0,
              },
            ],
          ])
        }
        replacementEvents={new Map()}
        isProcessing={false}
        bandStatus=""
      />,
    );

    expect(html.match(/warning-block/g)).toHaveLength(4);
    expect(html.match(/Agent error \(retrying\)/g)).toHaveLength(2);
    expect(html.match(/Try <strong>again<\/strong> shortly\./g)).toHaveLength(
      2,
    );
  });

  it("renders error diagnostics as markdown blocks without user controls", () => {
    const diagnostic: DisplayMessage = {
      id: "diagnostic-1",
      type: "diagnostic",
      content: [{ type: "text", text: "**The session is unavailable.**" }],
      diagnostic: {
        severity: "error",
        subject: "Failed to resume session",
      },
    };

    const html = renderToString(
      <MessageListWithTaskLinks
        taskTid={1}
        messages={[diagnostic]}
        blocks={new Map()}
        replacementEvents={new Map()}
        historyOperations={{ fork: {}, undo: {} }}
        isProcessing={false}
        bandStatus=""
        onEditMessage={() => {}}
        onUndo={() => {}}
      />,
    );

    expect(html).toContain("diagnostic-message diagnostic-error");
    expect(html).toContain("error-block");
    expect(html).toContain("Failed to resume session");
    expect(html).toContain("<strong>The session is unavailable.</strong>");
    expect(html).not.toContain("system-user-message");
    expect(html).not.toContain('title="Edit message"');
    expect(html).not.toContain('title="Undo from here"');
  });

  it("renders warning diagnostics as markdown blocks", () => {
    const diagnostic: DisplayMessage = {
      id: "diagnostic-warning-1",
      type: "diagnostic",
      content: [
        {
          type: "text",
          text: "- The latest turn could not be loaded.\n- Try reloading the task.",
        },
      ],
      diagnostic: { severity: "warning", subject: "History is incomplete" },
    };
    const html = renderToString(
      <MessageListWithTaskLinks
        taskTid={1}
        messages={[diagnostic]}
        blocks={new Map()}
        replacementEvents={new Map()}
        isProcessing={false}
        bandStatus=""
      />,
    );
    expect(html).toContain("diagnostic-message diagnostic-warning");
    expect(html).toContain("warning-block");
    expect(html).toContain("History is incomplete");
    const document = new DOMParser().parseFromString(html, "text/html");
    expect(document.querySelector(".warning-block ul li")?.textContent).toBe(
      "The latest turn could not be loaded.",
    );
    expect(html).toContain("The latest turn could not be loaded.");
  });

  it("renders attachments inside a session-start framed message", () => {
    const framed: DisplayMessage = {
      id: "cydo-start-1",
      uuid: "start-uuid-1",
      type: "user",
      isMeta: true,
      content: [
        { type: "text", text: "SYSTEM rendered prompt body" },
        { type: "image", data: "aGVsbG8=", media_type: "image/png" },
      ],
      cydoMetas: [
        {
          label: "Session start: blank",
          vars: { task_description: "what is in this picture?" },
          bodyVar: "task_description",
        },
      ],
    };

    const html = renderToString(
      <MessageListWithTaskLinks
        taskTid={1}
        messages={[framed]}
        blocks={new Map()}
        replacementEvents={new Map()}
        isProcessing={false}
        bandStatus=""
      />,
    );

    // the framed view must keep the attachment visible, not just the text:
    // losing it on replay made a briefly-shown image vanish from the task
    expect(html).toContain("user-image");
    expect(html).toContain("data:image/png;base64,aGVsbG8=");
    expect(html).toContain("what is in this picture?");
    // attachment above the prompt, matching plain user messages
    expect(html.indexOf("data:image/png")).toBeLessThan(
      html.indexOf("what is in this picture?"),
    );
  });

  it("renders a long chip-less session-start label as direct header text", () => {
    const label =
      "Session start: Review the implementation and verify the proposed changes";
    const html = renderToString(
      <MessageListWithTaskLinks
        taskTid={1}
        messages={[
          {
            id: "cydo-start-long-label",
            type: "user",
            isMeta: true,
            content: [{ type: "text", text: "SYSTEM rendered prompt body" }],
            cydoMetas: [
              {
                label,
                vars: { task_description: "Review the changes." },
                bodyVar: "task_description",
              },
            ],
          },
        ]}
        blocks={new Map()}
        replacementEvents={new Map()}
        isProcessing={false}
        bandStatus=""
      />,
    );
    const doc = new DOMParser().parseFromString(html, "text/html");
    const header = doc.querySelector(".system-user-header")!;
    const directText = Array.from(header.childNodes)
      .filter((node) => node.nodeType === Node.TEXT_NODE)
      .map((node) => node.textContent)
      .join("");
    expect(directText).toBe(label);
    expect(header.querySelector(".system-user-heading")).toBeNull();
  });

  it("hides message editing when the prompt UUID is ambiguous", () => {
    const prompt: DisplayMessage = {
      id: "prompt",
      uuid: "shared",
      seq: 4,
      type: "user",
      content: [{ type: "text", text: "Legacy prompt" }],
    };

    const html = renderToString(
      <MessageListWithTaskLinks
        taskTid={1}
        messages={[prompt]}
        blocks={new Map()}
        replacementEvents={
          new Map([
            [
              4,
              {
                type: "item/started",
                item_type: "user_message",
                item_id: "prompt",
                uuid: "shared",
                native_uuid_ambiguous: true,
              },
            ],
          ])
        }
        historyOperations={{ fork: {}, undo: {} }}
        isProcessing={false}
        bandStatus=""
        onEditMessage={() => {}}
      />,
    );

    expect(html).toContain("Legacy prompt");
    expect(html).not.toContain('title="Edit message"');
  });

  it("keeps a metadata-bearing CyDo nudge editable", () => {
    const nudge: DisplayMessage = {
      id: "cydo-nudge-1",
      uuid: "nudge-uuid-1",
      type: "user",
      isMeta: true,
      content: [{ type: "text", text: "Please continue." }],
      cydoMetas: [{ label: "Nudge", severity: "info" }],
    };

    const html = renderToString(
      <MessageListWithTaskLinks
        taskTid={1}
        messages={[nudge]}
        blocks={new Map()}
        replacementEvents={new Map()}
        historyOperations={{ fork: {}, undo: {} }}
        isProcessing={false}
        bandStatus=""
        onEditMessage={() => {}}
      />,
    );

    expect(html).toContain("Nudge");
    expect(html).toContain('title="Edit message"');
  });

  it("renders a copy button in the actions row for user messages", () => {
    const user: DisplayMessage = {
      id: "u",
      type: "user",
      content: [{ type: "text", text: "hello there" }],
    };
    const html = renderToString(
      <MessageListWithTaskLinks
        taskTid={1}
        messages={[user]}
        blocks={new Map()}
        replacementEvents={new Map()}
        isProcessing={false}
        bandStatus=""
      />,
    );
    expect(html).toContain("btn-copy");
  });

  it("renders copy buttons for a wrapped message body and full text", () => {
    const wrapped: DisplayMessage = {
      id: "s",
      type: "user",
      content: [{ type: "text", text: "[SYSTEM]...hello there...[/SYSTEM]" }],
      cydoMetas: [
        {
          label: "Session start: direct",
          vars: { task_description: "hello there" },
          bodyVar: "task_description",
        },
      ],
    };
    const html = renderToString(
      <MessageListWithTaskLinks
        taskTid={1}
        messages={[wrapped]}
        blocks={new Map()}
        replacementEvents={new Map()}
        isProcessing={false}
        bandStatus=""
      />,
    );
    const bodyCopies = html.match(/btn-copy/g) ?? [];
    // One button beside the body, one on the "Full message" pre block.
    expect(bodyCopies.length).toBeGreaterThanOrEqual(2);
    expect(html).toContain("system-user-body");
    expect(html).toContain("code-pre-wrap");
  });

  it("renders no copy button for image-only user messages", () => {
    const user: DisplayMessage = {
      id: "u",
      type: "user",
      content: [
        { type: "image", data: "aGk=", media_type: "image/png" } as never,
      ],
    };
    const html = renderToString(
      <MessageListWithTaskLinks
        taskTid={1}
        messages={[user]}
        blocks={new Map()}
        replacementEvents={new Map()}
        isProcessing={false}
        bandStatus=""
      />,
    );
    expect(html).not.toContain("btn-copy");
  });
});

describe("MessageList turn results", () => {
  function resultMessageList(
    resultData: Partial<NonNullable<DisplayMessage["resultData"]>>,
  ) {
    return (
      <LocalFileContext.Provider
        value={{
          tid: 1,
          baseDir: "/w",
          ancestorPaths: [],
          openInFileViewer: vi.fn(),
        }}
      >
        <MessageListWithTaskLinks
          taskTid={1}
          messages={[
            {
              id: "result",
              type: "result",
              content: [],
              resultData: {
                subtype: "error_during_execution",
                isError: true,
                numTurns: 1,
                durationMs: 0,
                totalCostUsd: 0,
                usage: { input_tokens: 0, output_tokens: 0 },
                ...resultData,
              },
            },
          ]}
          replacementEvents={new Map()}
          blocks={new Map()}
          isProcessing={false}
          bandStatus=""
        />
      </LocalFileContext.Provider>
    );
  }

  function renderResult(
    resultData: Partial<NonNullable<DisplayMessage["resultData"]>>,
  ) {
    return renderToString(resultMessageList(resultData));
  }

  it.each([
    ["/w/profile #2?100%/.claude.json", undefined],
    ["/w/profile #2?100%/.claude.json", "/w/profile #2?100%/.claude.json.bak"],
    ["/w/a\n\nb\rc/.claude.json", "/w/d\r\ne\n\nf/.claude.json.bak"],
  ])("links invalid config %j and backup %j", async (path, backupPath) => {
    const result = resultMessageList({
      startupFailureReason: "config_file_invalid",
      invalidConfigFile: {
        path,
        is_global: true,
        backup_searched: true,
        ...(backupPath ? { backup_path: backupPath } : {}),
      },
    });
    const root = roots.create();
    // Parsing serialized HTML normalizes carriage returns.
    await act(() => {
      render(result, root);
    });

    expect(root.querySelector(".result-header")?.textContent).toContain(
      "Refused to start: config_file_invalid",
    );
    const links = Array.from(
      root.querySelectorAll<HTMLAnchorElement>(".local-file-link-label"),
    );
    const paths = backupPath ? [path, backupPath] : [path];
    expect(links.map((link) => link.textContent)).toEqual(paths);
    expect(
      links.map((link) => new URL(link.href).searchParams.get("path")),
    ).toEqual(paths);
    expect(root.textContent.includes("Backup:")).toBe(Boolean(backupPath));
  });

  it("shows a turn the user stopped as a neutral divider, not a failure", () => {
    const html = renderResult({ endReason: "interrupted" });
    expect(html).toContain("result-divider result-interrupted");
    expect(html).not.toContain("result-error");
    expect(html).not.toContain("Session Failed");
  });

  it("expands a failed turn with the reason it stopped", () => {
    const html = renderResult({ endReason: "context_limit" });
    expect(html).toContain("result-message result-error");
    expect(html).toContain("Context limit reached");
  });

  it("keeps the generic headline for unnamed failures", () => {
    expect(renderResult({})).toContain("Session Failed");
  });

  it("shows failed turn errors when the turn produced no output", () => {
    const root = document.createElement("div");
    root.innerHTML = renderResult({ errors: ["Provider rejected the turn"] });
    const details = root.querySelector<HTMLDetailsElement>(".result-details");
    expect(details?.open).toBe(true);
    expect(details?.querySelector("pre")?.textContent).toBe(
      "Provider rejected the turn",
    );
    expect(root.querySelector(".result-text")).toBeNull();
  });

  it("uses a known API error headline ahead of the turn end reason", () => {
    const html = renderResult({
      endReason: "context_limit",
      apiError: "claude_code_version_too_old",
      apiErrorType: "invalid_request_error",
      apiErrorCode: "claude_code_version_too_old",
    });

    expect(html).toContain("Claude Code update required");
    expect(html).not.toContain("Context limit reached");
    expect(html).toContain("API error: claude_code_version_too_old");
    expect(html).toContain("Type: invalid_request_error");
    expect(html).toContain("Code: claude_code_version_too_old");
  });

  it("keeps the generic headline and shows an unknown API error kind", () => {
    const html = renderResult({ apiError: "future_api_error" });

    expect(html).toContain("Session Failed");
    expect(html).toContain("API error: future_api_error");
  });

  it("shows API error type and code without a kind", () => {
    const html = renderResult({
      apiErrorType: "invalid_request_error",
      apiErrorCode: "fixture_rejected",
    });

    expect(html).toContain("Type: invalid_request_error");
    expect(html).toContain("Code: fixture_rejected");
    expect(html).not.toContain("API error:");
  });

  it("discloses the deferred tool input on the paused result", () => {
    const input = { command: "pwd" };
    const root = document.createElement("div");
    root.innerHTML = renderResult({
      endReason: "auto_mode_stopped",
      deferredToolUse: { id: "toolu_deferred", name: "Bash", input },
    });

    expect(root.textContent).toContain("Paused on: Bash");
    const details = root.querySelector("details");
    expect(details?.querySelector("summary")?.textContent).toBe(
      "Deferred tool input",
    );
    expect(details?.querySelector("pre")?.textContent).toBe(
      JSON.stringify(input, null, 2),
    );
  });

  it("shows the paused tool on a successful deferred-tool result", () => {
    const html = renderResult({
      subtype: "success",
      isError: false,
      stopReason: "tool_deferred",
      deferredToolUse: {
        id: "toolu_deferred",
        name: "Bash",
        input: { command: "pwd" },
      },
    });
    expect(html).toContain("Paused on: Bash");
  });

  it("keeps the errors disclosure alongside an API error headline", () => {
    const root = document.createElement("div");
    root.innerHTML = renderResult({
      apiError: "max_output_tokens",
      errors: ["The response exceeded the output token limit."],
    });

    const details = root.querySelector("details");
    expect(details?.querySelector("summary")?.textContent).toBe("Errors (1)");
    expect(details?.querySelector("pre")?.textContent).toBe(
      "The response exceeded the output token limit.",
    );
  });
});

describe("MessageList approval reconciliation", () => {
  it.each([
    { scenario: "Claude replay", streaming: false, replay: true },
    {
      scenario: "Claude replay that moves the row",
      streaming: true,
      replay: true,
    },
    { scenario: "live nonce echo", streaming: false, replay: false },
  ])(
    "keeps an opened approval expanded after $scenario",
    async ({ streaming, replay }) => {
      const label = "Approve and retry";
      const permission =
        'Permission granted for this exact command only, as one whole string: "echo AUTO_MODE_FLAG blocked".';
      const content = [
        {
          type: "text" as const,
          text: `[SYSTEM: ${label}]\n\n${permission}\n\n[/SYSTEM]`,
        },
      ];
      const assistant: DisplayMessage = {
        id: "streaming-assistant",
        originSeq: 18,
        type: "assistant",
        content: [],
        streaming: true,
      };
      const pending: TaskState = {
        ...makeTaskState(1),
        msgIdCounter: 1,
        streamingMessageCount: streaming ? 1 : 0,
        messages: [
          ...(streaming ? [assistant] : []),
          {
            id: "pending-1",
            seq: 19,
            originSeq: 19,
            storedUser: true,
            type: "user",
            content,
            cydoMetas: [{ label }],
            nonce: replay ? undefined : "n1",
            nativeSubmissionUuid: replay ? "native-approval" : undefined,
            pending: true,
            isProvisional: true,
            ackState: 3,
          },
        ],
      };
      const root = document.createElement("div");
      const show = (state: TaskState) =>
        act(() => {
          render(
            <MessageListWithTaskLinks
              taskTid={1}
              messages={state.messages}
              replacementEvents={state.replacementEvents}
              blocks={state.blocks}
              isProcessing={false}
              bandStatus=""
            />,
            root,
          );
        });
      const expanded = () => root.querySelector(".system-user-expanded");

      try {
        await show(pending);
        await act(() => {
          root
            .querySelector<HTMLElement>(".system-user-message.pending")!
            .click();
        });
        expect(expanded()?.textContent ?? "").toContain(permission);

        const before = expanded();
        const echo = {
          type: "item/started" as const,
          item_id: "native-user",
          item_type: "user_message",
          content,
          ...(replay ? { is_replay: true } : { browser_nonce: "n1" }),
          uuid: "native-approval",
          meta: [{ label }],
        };
        const echoed = reduceMessage(pending, echo, 20, undefined, {
          base: 19,
          rowBase: streaming ? 18 : undefined,
        });
        expect(echoed.messages[0]).toMatchObject({
          uuid: "native-approval",
          seq: 20,
        });
        if (streaming) expect(echoed.messages[1]).toBe(assistant);
        await show(echoed);

        expect(expanded()?.textContent ?? "").toContain(permission);
        expect(expanded()).toBe(before);
      } finally {
        await act(() => {
          render(null, root);
        });
      }
    },
  );
});

it("preserves default-visible lifecycle and stderr row classes", () => {
  const started = reduceMessage(
    makeTaskState(1),
    { type: "task/started", task_id: "task-1", description: "watch logs" },
    0,
    undefined,
    { base: null },
  );
  const task = reduceMessage(
    started,
    { type: "process/stderr", text: "warning" },
    1,
  );
  const html = renderToString(
    <MessageListWithTaskLinks
      taskTid={1}
      messages={task.messages}
      replacementEvents={new Map()}
      blocks={task.blocks}
      isProcessing={false}
      bandStatus=""
    />,
  );
  expect(html).toContain('class="message task-lifecycle-message task-started"');
  expect(html).toContain('class="message stderr-message"');
});

it("renders lifecycle notification extras once", () => {
  const started = reduceMessage(
    makeTaskState(1),
    {
      type: "task/started",
      task_id: "task-1",
      run_id: "run-1",
      description: "watch logs",
    },
    0,
    undefined,
    { base: null },
  );
  const completed = reduceMessage(
    started,
    {
      type: "task/notification",
      task_id: "task-1",
      run_id: "run-1",
      status: "completed",
      extras: { notificationDetail: "diagnostic marker" },
    },
    1,
    undefined,
    { base: 0, launcherBase: null },
  );
  const root = document.createElement("div");
  root.innerHTML = renderToString(
    <DevModeContext.Provider value={true}>
      <MessageListWithTaskLinks
        taskTid={1}
        messages={completed.messages}
        replacementEvents={new Map()}
        blocks={completed.blocks}
        isProcessing={false}
        bandStatus=""
      />
    </DevModeContext.Provider>,
  );
  const extras = root.querySelectorAll(".unknown-extra-fields");
  expect(extras).toHaveLength(1);
  expect(extras[0]?.textContent).toContain("diagnostic marker");
});

it("renders a nested text item whose ID was used in its parent turn", () => {
  const events: AgnosticEvent[] = [
    {
      type: "item/started",
      item_type: "tool_use",
      item_id: "cc-block-0",
      name: "Agent",
    },
    {
      type: "item/completed",
      item_id: "cc-block-0",
      input: { description: "Review files", prompt: "Review files" },
    },
    {
      type: "item/started",
      item_type: "text",
      item_id: "cc-block-0",
      parent_tool_use_id: "cc-block-0",
      text: "separately scoped child",
    },
  ];
  let task = makeTaskState(7);
  const frame = fixtureEventStream();
  for (const event of events) task = reduceMessage(task, ...frame(event));
  expect(
    [...task.blocks.values()].filter((block) => block.itemId === "cc-block-0"),
  ).toHaveLength(2);
  const html = renderToString(
    <MessageListWithTaskLinks
      taskTid={7}
      messages={task.messages}
      blocks={task.blocks}
      replacementEvents={task.replacementEvents}
      isProcessing={false}
      bandStatus=""
    />,
  );
  expect(html).toContain("separately scoped child");
});

function nestedTranscript(task: TaskState, store?: TaskStore) {
  return (
    <MessageListWithTaskLinks
      taskTid={7}
      messages={task.messages}
      blocks={task.blocks}
      outbox={task.outbox}
      pendingSeals={task.pendingSeals}
      inputState={task.inputState}
      store={store}
      replacementEvents={task.replacementEvents}
      isProcessing={false}
      bandStatus=""
    />
  );
}

function nestedTexts(container: Element) {
  return Array.from(
    container.querySelectorAll(".text-content"),
    (text) => text.textContent,
  );
}

it("renders both child turns once when their text IDs collide with their Agent tool", () => {
  const events: AgnosticEvent[] = [
    {
      type: "item/started",
      item_type: "tool_use",
      item_id: "cc-block-0",
      name: "Agent",
    },
    { type: "item/completed", item_id: "cc-block-0" },
    {
      type: "item/started",
      item_type: "text",
      item_id: "cc-block-0",
      parent_tool_use_id: "cc-block-0",
      text: "First child opening",
    },
    {
      type: "item/started",
      item_type: "text",
      item_id: "cc-block-1",
      parent_tool_use_id: "cc-block-0",
      text: "First child continuation",
    },
    { type: "turn/stop", parent_tool_use_id: "cc-block-0" },
    {
      type: "item/started",
      item_type: "text",
      item_id: "cc-block-0",
      parent_tool_use_id: "cc-block-0",
      text: "Second child turn",
    },
    { type: "turn/stop", parent_tool_use_id: "cc-block-0" },
  ];
  const frame = fixtureEventStream();
  const task = events.reduce(
    (task, event) => reduceMessage(task, ...frame(event)),
    makeTaskState(7),
  );
  const root = document.createElement("div");
  root.innerHTML = renderToString(nestedTranscript(task));

  const containers = root.querySelectorAll(".sub-agent-messages");
  expect(containers).toHaveLength(1);
  expect(
    Array.from(
      containers[0]!.querySelectorAll(".message-wrapper"),
      nestedTexts,
    ),
  ).toEqual([
    ["First child opening", "First child continuation"],
    ["Second child turn"],
  ]);
});

it("bounds nesting work for sibling text rows with reused item IDs", () => {
  const ids = Array.from({ length: 8 }, (_, i) => `cc-block-${i}`);
  const childTexts = ids.map((parent) =>
    ids.map((id) => `Output for ${parent} item ${id}`),
  );
  let task = makeTaskState(7);
  const frame = fixtureEventStream();
  const apply = (event: AgnosticEvent) => {
    task = reduceMessage(task, ...frame(event));
  };
  for (const id of ids) {
    apply({
      type: "item/started",
      item_type: "tool_use",
      item_id: id,
      name: "Agent",
    });
    apply({ type: "item/completed", item_id: id });
  }
  for (const [parentIndex, parent] of ids.entries()) {
    for (const [itemIndex, id] of ids.entries()) {
      apply({
        type: "item/started",
        item_type: "text",
        item_id: id,
        parent_tool_use_id: parent,
        text: childTexts[parentIndex]![itemIndex]!,
      });
      apply({ type: "item/completed", item_id: id });
    }
  }
  expect(task.messages).toHaveLength(9);
  expect(task.blocks.size).toBe(72);

  // eslint-disable-next-line @typescript-eslint/unbound-method -- Forward with the original receiver and restore the original method.
  const get = Map.prototype.get;
  const hooks = options as { __r?: (vnode: VNode) => void };
  const beforeRender = hooks.__r;
  let lookups = 0;
  let nestedRenders = 0;
  const transcript = nestedTranscript(task);
  let html: string;
  Map.prototype.get = function <K, V>(this: Map<K, V>, key: K): V | undefined {
    if (typeof key === "string" && /^cc-block-\d+$/.test(key)) lookups++;
    return get.call(this, key);
  };
  hooks.__r = (vnode) => {
    if (
      typeof vnode.type === "function" &&
      /^NestedAssistantMessage2?$/.test(vnode.type.name)
    ) {
      nestedRenders++;
    }
    beforeRender?.(vnode);
  };
  try {
    html = renderToString(transcript);
  } finally {
    Map.prototype.get = get;
    hooks.__r = beforeRender;
  }

  const root = document.createElement("div");
  root.innerHTML = html;
  const containers = root.querySelectorAll(".sub-agent-messages");
  expect(containers).toHaveLength(8);
  expect(
    root.querySelector(".sub-agent-messages .sub-agent-messages"),
  ).toBeNull();
  expect(Array.from(containers, nestedTexts)).toEqual(childTexts);
  expect(nestedRenders).toBe(8);
  expect(lookups).toBeLessThanOrEqual(task.blocks.size + task.messages.length);
});

function stubResizeObserver() {
  vi.stubGlobal(
    "ResizeObserver",
    class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
  );
  onTestFinished(() => {
    vi.unstubAllGlobals();
  });
}

it("bounds child comparisons when an outbox row is added beside owners sharing a tool ID", () => {
  stubResizeObserver();
  const toolId = "shared-agent";
  const owners = 8;
  const children = 16;
  const events: AgnosticEvent[] = [];
  for (let i = 0; i < owners; i++) {
    events.push(
      {
        type: "item/started",
        item_type: "tool_use",
        item_id: toolId,
        name: "Agent",
      },
      { type: "item/completed", item_id: toolId },
      { type: "turn/stop" },
    );
  }
  for (let i = 0; i < children; i++) {
    events.push(
      {
        type: "item/started",
        item_type: "text",
        item_id: `child-${i}`,
        parent_tool_use_id: toolId,
        text: `Child ${i}`,
      },
      { type: "turn/stop", parent_tool_use_id: toolId },
    );
  }
  const frame = fixtureEventStream();
  const task = events.reduce(
    (task, event) => reduceMessage(task, ...frame(event)),
    makeTaskState(7),
  );
  const root = roots.create();
  const store = new TaskStore();
  roots.render(nestedTranscript(task, store), root);
  const nested = () =>
    Array.from(root.querySelectorAll(".sub-agent-messages"), nestedTexts);
  const expected = Array.from({ length: owners }, () =>
    Array.from({ length: children }, (_, i) => `Child ${i}`),
  );
  expect(nested()).toEqual(expected);

  const firstChild = task.messages.find(
    (message) => message.parentToolUseId === toolId,
  );
  // Count visits in child-bucket scans even when they cause no row render.
  const some = Array.prototype.some;
  let visits = 0;
  const scan = vi.spyOn(Array.prototype, "some").mockImplementation(function (
    this: unknown[],
    predicate,
    thisArg,
  ) {
    if (this[0] !== firstChild) return some.call(this, predicate, thisArg);
    return some.call(this, (child, index, array) => {
      visits++;
      return predicate.call(thisArg, child, index, array);
    });
  });
  const nonce = "shared-agent-outbox";
  try {
    void act(() => {
      const current = store.getByTid(7)!;
      store.publish(
        [
          [
            current.uuid,
            {
              ...current,
              outbox: [
                {
                  id: nonce,
                  text: "Queued alongside agents",
                  images: [],
                  state: "queued",
                },
              ],
            },
          ],
        ],
        "always",
      );
    });
    expect(root.querySelector(`#msg-user-nonce-${nonce}`)).not.toBeNull();
    expect(nested()).toEqual(expected);
  } finally {
    scan.mockRestore();
  }
  expect(visits).toBeLessThanOrEqual(children);
});

function withHeldPassiveEffects(
  run: (
    flushRenders: () => void,
    passiveEffects: readonly (() => void)[],
  ) => void,
) {
  void act(() => {
    // Preact invokes both schedulers as standalone callbacks.
    // eslint-disable-next-line @typescript-eslint/unbound-method
    const { debounceRendering, requestAnimationFrame } = options;
    const renders: Array<() => void> = [];
    const passiveEffects: Array<() => void> = [];
    options.debounceRendering = (flush) => renders.push(flush);
    options.requestAnimationFrame = (flush) => passiveEffects.push(flush);
    const flushRenders = () => {
      while (renders.length) renders.shift()!();
    };
    try {
      run(flushRenders, passiveEffects);
    } finally {
      options.debounceRendering = debounceRendering;
      options.requestAnimationFrame = requestAnimationFrame;
      for (const flush of passiveEffects) requestAnimationFrame!(flush);
    }
  });
}

it("shows a child published before its newly mounted owner runs passive effects", () => {
  stubResizeObserver();
  const store = new TaskStore();
  let task = makeTaskState(7);
  const uuid = task.uuid;
  let committedMessages = 0;
  const frame = fixtureEventStream();
  function publish(...events: AgnosticEvent[]) {
    for (const event of events) task = reduceMessage(task, ...frame(event));
    store.publish([[uuid, task]], "always");
  }
  function Transcript() {
    const frame = useTaskProjection(uuid, transcriptFrame)!;
    useLayoutEffect(() => {
      committedMessages = frame.messages.length;
    }, [frame.messages]);
    return (
      <MessageList
        containerRef={createRef()}
        taskTid={7}
        taskUuid={uuid}
        messages={frame.messages}
        replacementEvents={frame.replacementEvents}
        isProcessing={false}
        bandStatus=""
      />
    );
  }
  publish();
  const root = roots.create();
  roots.render(
    <TaskStoreContext.Provider value={store}>
      <Transcript />
    </TaskStoreContext.Provider>,
    root,
  );

  const childText = () =>
    root.querySelector(".sub-agent-messages")?.textContent ?? "";
  let beforePassiveEffects = "";
  withHeldPassiveEffects((flushRenders, passiveEffects) => {
    publish(
      {
        type: "item/started",
        item_type: "tool_use",
        item_id: "new-agent",
        name: "Agent",
      },
      { type: "item/completed", item_id: "new-agent" },
    );
    flushRenders();
    expect(root.querySelector("#tool-new-agent")).not.toBeNull();
    expect(passiveEffects.length).toBeGreaterThan(0);

    const ownerMessageCount = committedMessages;
    publish({
      type: "item/started",
      item_type: "text",
      item_id: "late-child",
      parent_tool_use_id: "new-agent",
      text: "Child before passive effects",
    });
    flushRenders();
    expect(committedMessages).toBe(ownerMessageCount + 1);
    beforePassiveEffects = childText();
  });
  expect(childText()).toContain("Child before passive effects");
  expect(beforePassiveEffects).toContain("Child before passive effects");
});

it("shows a text delta published before its newly mounted row runs passive effects", () => {
  stubResizeObserver();
  const store = new TaskStore();
  let task = makeTaskState(7);
  const uuid = task.uuid;
  const frame = fixtureEventStream();
  function publish(event: AgnosticEvent) {
    task = reduceMessage(task, ...frame(event));
    store.publish([[uuid, task]], "always");
  }
  function Transcript() {
    const frame = useTaskProjection(uuid, transcriptFrame)!;
    return (
      <MessageList
        containerRef={createRef()}
        taskTid={7}
        taskUuid={uuid}
        messages={frame.messages}
        replacementEvents={frame.replacementEvents}
        isProcessing={false}
        bandStatus=""
      />
    );
  }
  store.publish([[uuid, task]], "always");
  const root = roots.create();
  roots.render(
    <TaskStoreContext.Provider value={store}>
      <Transcript />
    </TaskStoreContext.Provider>,
    root,
  );

  const rowText = () => root.querySelector(".assistant-message")?.textContent;
  withHeldPassiveEffects((flushRenders, passiveEffects) => {
    publish({
      type: "item/started",
      item_type: "text",
      item_id: "streamed-text",
      text: "Initial text",
    });
    flushRenders();
    expect(rowText()).toContain("Initial text");
    expect(passiveEffects.length).toBeGreaterThan(0);

    const messages = task.messages;
    const blocks = task.blocks;
    publish({
      type: "item/delta",
      item_id: "streamed-text",
      delta_type: "text_delta",
      content: " with a delta",
    });
    expect(task.messages).toBe(messages);
    expect(task.blocks).not.toBe(blocks);
    flushRenders();
    expect(rowText()).toContain("Initial text with a delta");
  });
});

it("keeps standalone lifecycle display fields after appending an update to source", () => {
  const started = {
    type: "task/started",
    task_id: "bash-1",
    task_type: "local_bash",
    description: "Check the build",
  } as const;
  const updated = {
    type: "task/updated",
    task_id: started.task_id,
    status: "killed",
  } as const;
  const state = reduceMessage(
    reduceMessage(makeTaskState(1), started, 1, undefined, { base: null }),
    updated,
    2,
    undefined,
    { base: 1 },
  );
  expect(state.messages[0]?.rawSource).toEqual([started, updated]);
  const root = document.createElement("div");
  root.innerHTML = renderToString(
    <MessageListWithTaskLinks
      taskTid={1}
      messages={state.messages}
      replacementEvents={new Map()}
      blocks={state.blocks}
      isProcessing={false}
      bandStatus=""
    />,
  );
  const row = root.querySelector(".task-lifecycle-message.task-started");
  expect(row?.querySelector(".task-lifecycle-label")?.textContent).toBe(
    "Task started",
  );
  expect(row?.querySelector(".task-lifecycle-type")?.textContent).toBe(
    "local_bash",
  );
  expect(row?.querySelector(".task-lifecycle-desc")?.textContent).toBe(
    "Check the build",
  );
  expect(row?.querySelector(".task-lifecycle-state")?.textContent).toBe(
    "killed",
  );
});

describe("native task status in tool headers", () => {
  it.each([true, false])(
    "retains the first completion display and late source with a matching tool: %s",
    (matched) => {
      const start = {
        type: "task/started",
        task_id: "nested-agent",
        run_id: "nested-run",
        tool_use_id: "nested-call",
        is_backgrounded: true,
      } as const;
      const patch = {
        type: "task/updated",
        task_id: start.task_id,
        run_id: start.run_id,
        status: "completed",
        ...(!matched && { error: "Initial error" }),
      } as const;
      const completion = {
        type: "task/notification",
        task_id: start.task_id,
        run_id: start.run_id,
        status: "completed",
        summary: "nested-done",
      } as const;
      const duplicate = { ...completion, summary: "Changed summary" };
      const lateError = {
        type: "task/updated",
        task_id: start.task_id,
        run_id: start.run_id,
        error: "Late error",
      } as const;
      const lateBackground = {
        type: "task/updated",
        task_id: start.task_id,
        run_id: start.run_id,
        is_backgrounded: true,
      } as const;
      let state = makeTaskState(1);
      if (matched) {
        state = reduceMessage(
          state,
          {
            type: "item/started",
            item_type: "tool_use",
            item_id: start.tool_use_id,
            name: "Agent",
          },
          0,
          undefined,
          { rowBase: 0 },
        );
        state = reduceMessage(
          state,
          {
            type: "item/result",
            item_id: start.tool_use_id,
            content: "Agent launched",
          },
          1,
          undefined,
          { base: 0 },
        );
      }
      const events = [
        start,
        patch,
        completion,
        duplicate,
        lateError,
        lateBackground,
      ];
      events.forEach((event, i) => {
        const refs =
          event.type === "task/notification"
            ? { base: matched ? null : 1, launcherBase: matched ? 0 : null }
            : { base: matched ? 0 : i === 0 ? null : 1 };
        state = reduceMessage(
          state,
          event,
          i + (matched ? 2 : 1),
          undefined,
          refs,
        );
      });
      const root = document.createElement("div");
      root.innerHTML = renderToString(
        <MessageListWithTaskLinks
          taskTid={1}
          messages={state.messages}
          replacementEvents={new Map()}
          blocks={state.blocks}
          isProcessing={false}
          bandStatus=""
        />,
      );
      expect(root.innerHTML).not.toContain("Changed summary");
      expect(root.innerHTML).not.toContain("Late error");
      if (matched) {
        expect(
          root
            .querySelector(".tool-header .action-icon")
            ?.getAttribute("title"),
        ).toBe("nested-done");
        expect(state.messages).toHaveLength(1);
        expect(state.messages[0]?.rawSource).toEqual(
          expect.arrayContaining(events),
        );
        expect(state.messages[0]?.seq).toEqual(
          expect.arrayContaining([2, 3, 4, 5, 6, 7]),
        );
      } else {
        const badge = root.querySelector(
          ".task-lifecycle-state.task-state-completed",
        );
        expect(badge?.textContent).toBe("completed: Initial error");
        expect(badge?.getAttribute("title")).toBe("Initial error");
        expect(
          root.querySelector(".task-notification .task-lifecycle-desc")
            ?.textContent,
        ).toBe("nested-done");
        expect(state.messages).toHaveLength(2);
        expect(state.messages[0]).toMatchObject({
          rawSource: [start, patch, duplicate, lateError, lateBackground],
          seq: [1, 2, 4, 5, 6],
        });
        expect(state.messages[1]).toMatchObject({
          rawSource: completion,
          seq: 3,
        });
      }
    },
  );

  it("shows the background state and completion on the nested launching call", async () => {
    const root = document.createElement("div");
    let s = makeTaskState(1);
    let seq = 0;
    const apply = (...events: [AgnosticEvent, HistoryReferences?][]) => {
      for (const [event, refs] of events)
        s = reduceMessage(s, event, seq++, undefined, refs);
    };
    const draw = () =>
      act(() => {
        render(
          <MessageListWithTaskLinks
            taskTid={1}
            messages={s.messages}
            replacementEvents={new Map()}
            blocks={s.blocks}
            isProcessing={false}
            bandStatus=""
          />,
          root,
        );
      });
    const parent = "#tool-parent-agent > .tool-header";
    const child = ".sub-agent-messages #tool-child-agent > .tool-header";
    const running = '[title="Running in background"]';
    const foregroundStart = {
      type: "task/started",
      task_id: "parent-task",
      run_id: "parent-run",
      tool_use_id: "parent-agent",
      is_backgrounded: false,
    } as const;

    vi.stubGlobal(
      "ResizeObserver",
      class {
        observe() {}
        unobserve() {}
        disconnect() {}
      },
    );

    try {
      apply(
        [
          {
            type: "item/started",
            item_type: "tool_use",
            item_id: "parent-agent",
            name: "Agent",
          },
          { rowBase: 0 },
        ],
        [{ type: "item/completed", item_id: "parent-agent" }, { base: 0 }],
        [foregroundStart, { base: 0 }],
        [
          {
            type: "item/started",
            item_type: "tool_use",
            item_id: "child-agent",
            parent_tool_use_id: "parent-agent",
            name: "Agent",
          },
          { rowBase: 3 },
        ],
        [{ type: "item/completed", item_id: "child-agent" }, { base: 3 }],
      );
      await draw();
      expect(root.querySelector(`${child} .tool-icon-spinner`)).not.toBeNull();

      apply(
        [
          {
            type: "task/started",
            task_id: "child-task",
            run_id: "run-1",
            tool_use_id: "child-agent",
            is_backgrounded: true,
          },
          { base: 3 },
        ],
        [
          {
            type: "item/result",
            item_id: "child-agent",
            content: "Agent launched",
          },
          { base: 3 },
        ],
      );
      await draw();
      expect(root.querySelector(`${child} ${running}`)).not.toBeNull();
      expect(root.querySelector(`${child} .tool-icon-spinner`)).toBeNull();
      expect(root.querySelector(`${parent} ${running}`)).toBeNull();

      apply([
        {
          type: "task/notification",
          task_id: "child-task",
          run_id: "run-1",
          tool_use_id: "child-agent",
          status: "completed",
          summary: "Child finished",
        },
        { base: null, launcherBase: 3 },
      ]);
      await draw();
      expect(
        root.querySelector(`${child} [title="Child finished"]`),
      ).not.toBeNull();
      expect(root.querySelector(`${child} ${running}`)).toBeNull();
      apply([
        {
          ...foregroundStart,
          type: "task/notification",
          status: "completed",
          summary: "Parent finished",
        },
        { base: null, launcherBase: 0 },
      ]);
      await draw();
      expect(root.querySelector(`${parent} .tool-icon-spinner`)).not.toBeNull();
      expect(
        root.querySelector(`${parent} [title="Parent finished"]`),
      ).toBeNull();

      apply([
        {
          type: "item/result",
          item_id: "parent-agent",
          content: "Agent done",
        },
        { base: 0 },
      ]);
      await draw();
      expect(root.querySelector(`${parent} .tool-icon svg`)).not.toBeNull();
      expect(root.querySelector(`${parent} .tool-icon-spinner`)).toBeNull();
      expect(
        root.querySelector(`${parent} [title="Parent finished"]`),
      ).toBeNull();
      expect(root.querySelector(".task-lifecycle-message")).toBeNull();
    } finally {
      await act(() => {
        render(null, root);
      });
      vi.unstubAllGlobals();
    }
  });
});

describe("MessageList history window", () => {
  function renderWindow(root: HTMLDivElement, state: TaskState) {
    roots.render(
      <MessageListWithTaskLinks
        taskTid={1}
        messages={state.messages}
        blocks={state.blocks}
        replacementEvents={state.replacementEvents}
        isProcessing={false}
        bandStatus=""
        historyOperations={{ fork: {}, undo: {} }}
        onEditMessage={vi.fn()}
        historyWindow={{
          start: state.historyWindowStart,
          expanding: false,
          loadMore: vi.fn(),
          loadAll: vi.fn(),
        }}
      />,
      root,
    );
  }

  it("retains the right DOM node when two protocol rows share a browser nonce", async () => {
    stubResizeObserver();
    const root = roots.create();
    const initial = { ...makeTaskState(1), driver: "claude" as const };
    const operations: HistoryOperation[] = [
      {
        kind: "unconfirmed",
        seq: 0,
        browserNonce: "00000000-0000-4000-8000-000000000001",
        base: null,
        event: {
          type: "item/started",
          item_type: "user_message",
          item_id: "receipt",
          content: [{ type: "text", text: "Submitted copy" }],
        },
      },
      {
        kind: "event",
        seq: 1,
        ts: 1,
        event: {
          type: "item/started",
          item_type: "user_message",
          item_id: "pending",
          uuid: "pending",
          browser_nonce: "00000000-0000-4000-8000-000000000001",
          pending: true,
          is_replay: true,
          content: [{ type: "text", text: "Agent replay copy" }],
        },
      },
      {
        kind: "event",
        seq: 2,
        ts: 2,
        refs: { base: 0 },
        event: {
          type: "user_message/consumed",
          uuid: "",
          correlation_id: "00000000-0000-4000-8000-000000000001",
          consumed_as: "cancelled",
        },
      },
    ];
    const prefix = replay(initial, operations.slice(0, 2), 0);
    renderWindow(root, prefix);
    const rows = [...root.querySelectorAll(".message-wrapper")];
    expect(rows.map((node) => node.textContent)).toEqual([
      expect.stringContaining("Submitted copy"),
      expect.stringContaining("Agent replay copy"),
    ]);
    await act(() => {
      rows[1]!.querySelector<HTMLButtonElement>(".view-source-btn")!.click();
    });
    expect(rows[1]!.classList.contains("show-source")).toBe(true);
    const result = reduceMessage(prefix, operations[2]!.event, 2, 2, {
      base: 0,
    });
    renderWindow(root, result);
    const survivor = root.querySelector(".message-wrapper")!;
    expect(survivor.getAttribute("data-native-id")).toBe("pending");
    expect(new Set(rows.map((node) => node.id)).size).toBe(2);
    expect(survivor.classList.contains("show-source")).toBe(true);
    expect(survivor).toBe(rows[1]);
  });

  it.each([
    { epoch: "0123456789abcdef0123456789abcdef", generation: 2 },
    { epoch: "fedcba9876543210fedcba9876543210", generation: 1 },
  ])(
    "remounts replaced rows in lineage $epoch generation $generation",
    async (replacement) => {
      stubResizeObserver();
      const root = roots.create();
      const initial = makeTaskState(1);
      const lineage = {
        epoch: "0123456789abcdef0123456789abcdef",
        generation: 1,
      };
      const load = (
        task: TaskState,
        start: number,
        version: typeof lineage,
        text: string,
      ) => {
        let next = applyTaskControl(enqueueHistoryRequest(task, "replace"), {
          type: "task_history_start",
          outline: [],
          tid: task.tid!,
          ...version,
          total: 2 - start,
          history_length: 2,
          window_start: start,
          user_before_window: start > 0,
        });
        for (let seq = start; seq < 2; seq++) {
          next = reduceTaskEvent(
            next,
            {
              type: "item/started",
              item_type: "user_message",
              item_id: `user-${seq}`,
              content: [{ type: "text", text: seq === 0 ? "Earlier" : text }],
            },
            seq,
            0,
            { base: null },
          );
        }
        return applyTaskControl(next, {
          type: "task_history_end",
          tid: task.tid!,
        });
      };

      const bounded = load(initial, 1, lineage, "Original");
      renderWindow(root, bounded);
      const original = root.querySelector(".message-wrapper")!;
      await act(() => {
        original.querySelector<HTMLButtonElement>(".view-source-btn")!.click();
      });
      expect(original.classList.contains("show-source")).toBe(true);

      const expanded = load(bounded, 0, lineage, "Original");
      renderWindow(root, expanded);
      expect(expanded.messages[1]!.id).toBe(bounded.messages[0]!.id);
      expect(root.querySelectorAll(".message-wrapper")[1]).toBe(original);
      expect(original.classList.contains("show-source")).toBe(true);

      const replaced = load(expanded, 0, replacement, "Replacement");
      renderWindow(root, replaced);
      const row = root.querySelectorAll(".message-wrapper")[1]!;
      expect(row.textContent).toContain("Replacement");
      expect(row.classList.contains("show-source")).toBe(false);
      expect(replaced.messages[1]!.id).not.toBe(expanded.messages[1]!.id);
    },
  );

  it("keeps the edited row mounted when replay inserts earlier rows", async () => {
    stubResizeObserver();
    const root = roots.create();
    const { driver, frames } = recordedWindows[0]!;
    const operations = frames.map(
      (frame): HistoryOperation => ({
        kind: "event",
        event: frame.event as AgnosticEvent,
        seq: frame.seq,
        ts: frame.seq,
        refs: {
          base: frame.base,
          rowBase: frame.row_base,
        },
      }),
    );
    const narrow = replay({ ...makeTaskState(1), driver }, operations, 3);
    renderWindow(root, narrow);
    expect(root.querySelector(".assistant-message")).toBeNull();
    await act(() => {
      root.querySelector<HTMLButtonElement>('[title="Edit message"]')!.click();
    });
    const message = root.querySelector(".user-message")!;
    const editor =
      root.querySelector<HTMLTextAreaElement>(".editing textarea")!;
    expect(editor.value).toBe("Prompt");

    renderWindow(root, replay(narrow, operations, 0));
    const earlier = root.querySelector(".assistant-message")!;
    expect(earlier.compareDocumentPosition(message)).toBe(
      Node.DOCUMENT_POSITION_FOLLOWING,
    );
    expect(message.isConnected).toBe(true);
    expect(root.querySelector(".user-message")).toBe(message);
    expect(root.querySelector(".editing textarea")).toBe(editor);
  });

  it("keeps a tool call expanded when replay widens the window", async () => {
    stubResizeObserver();
    const root = roots.create();
    const operations: HistoryOperation[] = [];
    let start = 0;
    for (const op of replayStream("claude", 42, { windowed: true })) {
      if (op.kind !== "event") continue;
      if (
        op.event.type === "item/started" &&
        op.event.item_id === "turn-1-user"
      )
        start = op.seq;
      if (
        op.event.type === "item/started" &&
        op.event.item_id === "turn-2-user"
      )
        break;
      operations.push(op);
    }
    expect(start).toBeGreaterThan(0);
    const narrow = replay(
      { ...makeTaskState(1), driver: "claude" },
      operations,
      start,
    );
    renderWindow(root, narrow);

    const header = () =>
      root.querySelector<HTMLElement>("#tool-turn-1-read .tool-header");
    expect(header()?.getAttribute("aria-expanded")).toBe("false");
    await act(() => {
      header()!.click();
    });
    expect(header()?.getAttribute("aria-expanded")).toBe("true");

    const toolRow = header()!.closest(".message-wrapper")!;
    const before = new Set(root.querySelectorAll(".message-wrapper"));
    renderWindow(root, replay(narrow, operations, 0));
    const inserted = [...root.querySelectorAll(".message-wrapper")].filter(
      (row) => !before.has(row),
    );
    expect(
      inserted.some(
        (row) =>
          row.compareDocumentPosition(toolRow) ===
          Node.DOCUMENT_POSITION_FOLLOWING,
      ),
    ).toBe(true);
    expect(header()?.getAttribute("aria-expanded")).toBe("true");
  });

  it("shows expansion controls only when there is earlier history", async () => {
    const root = document.createElement("div");
    const loadMore = vi.fn();
    const loadAll = vi.fn();
    const show = (start: number, expanding = false) =>
      act(() => {
        render(
          <MessageListWithTaskLinks
            taskTid={1}
            messages={[]}
            replacementEvents={new Map()}
            blocks={new Map()}
            isProcessing={false}
            bandStatus=""
            historyWindow={{ start, expanding, loadMore, loadAll }}
          />,
          root,
        );
      });
    const row = () => root.querySelector(".history-window-row");
    const button = (action: string) =>
      row()!.querySelector<HTMLButtonElement>(
        `[data-testid="history-load-${action}"]`,
      );

    try {
      await show(0);
      expect(row()).toBeNull();

      await show(9, true);
      const inner = root.querySelector(".message-list-inner");
      expect(inner?.firstElementChild).toBe(row());
      expect(button("more")?.disabled).toBe(true);
      expect(button("all")?.disabled).toBe(true);
      expect(row()!.querySelector(".session-loading-progress")).not.toBeNull();

      await show(9);
      expect(button("more")?.disabled).toBe(false);
      expect(button("all")?.disabled).toBe(false);
      await act(() => {
        button("more")!.click();
      });
      expect(loadMore).toHaveBeenCalledOnce();
      expect(loadAll).not.toHaveBeenCalled();
      await act(() => {
        button("all")!.click();
      });
      expect(loadAll).toHaveBeenCalledOnce();
    } finally {
      await act(() => {
        render(null, root);
      });
    }
  });
});

it("shares one nesting evaluation across two mounted lists", async () => {
  stubResizeObserver();
  const store = new TaskStore();
  const tid = 7;
  let task = makeTaskState(tid);
  const { uuid } = task;
  const frame = fixtureEventStream();
  function publish(...events: AgnosticEvent[]) {
    for (const event of events) task = reduceMessage(task, ...frame(event));
    store.publish([[uuid, task]], "always");
  }
  function Transcript() {
    const frame = useTaskProjection(uuid, transcriptFrame)!;
    return (
      <MessageList
        containerRef={createRef()}
        taskTid={tid}
        taskUuid={uuid}
        messages={frame.messages}
        replacementEvents={frame.replacementEvents}
        isProcessing={false}
        bandStatus=""
      />
    );
  }
  const evaluations = () =>
    store.projectionEvaluations!.get("timelineNesting") ?? 0;
  publish(
    {
      type: "item/started",
      item_type: "tool_use",
      item_id: "agent",
      name: "Agent",
    },
    { type: "item/completed", item_id: "agent" },
    {
      type: "item/started",
      item_type: "text",
      item_id: "child",
      parent_tool_use_id: "agent",
      text: "Initial child output",
    },
  );

  const root = roots.create();
  roots.render(
    <TaskStoreContext.Provider value={store}>
      <Transcript />
      <Transcript />
    </TaskStoreContext.Provider>,
    root,
  );
  const childTexts = () =>
    Array.from(
      root.querySelectorAll(".sub-agent-messages"),
      (node) => node.textContent,
    );
  expect(childTexts()).toEqual([
    expect.stringContaining("Initial child output"),
    expect.stringContaining("Initial child output"),
  ]);
  const beforeDelta = evaluations();
  const groupsBeforeDelta = timelineGroupingCalls.count;

  await act(() => {
    publish({
      type: "item/delta",
      item_id: "child",
      delta_type: "text_delta",
      content: " with a delta",
    });
  });

  expect(childTexts()).toEqual([
    expect.stringContaining("Initial child output with a delta"),
    expect.stringContaining("Initial child output with a delta"),
  ]);
  expect(evaluations() - beforeDelta).toBe(1);
  expect(timelineGroupingCalls.count - groupsBeforeDelta).toBe(0);

  const beforeCompletion = evaluations();
  const groupsBeforeCompletion = timelineGroupingCalls.count;

  await act(() => {
    publish({
      type: "item/completed",
      item_id: "child",
      text: "Final child output",
    });
  });

  expect(childTexts()).toEqual([
    expect.stringContaining("Final child output"),
    expect.stringContaining("Final child output"),
  ]);
  expect(evaluations() - beforeCompletion).toBe(1);
  expect(timelineGroupingCalls.count - groupsBeforeCompletion).toBe(1);
});
describe("bundled system messages", () => {
  const first = {
    label: "First question",
    text: "[SYSTEM: First]\n\nFirst body\n\n[/SYSTEM]",
    vars: { message: "First body" },
    bodyVar: "message",
  };
  const second = {
    label: "Second question",
    text: "[SYSTEM: Second]\n\nSecond body\n\n[/SYSTEM]",
    vars: { message: "Second body" },
    bodyVar: "message",
  };
  const result = {
    label: "Sub-task results",
    text: "[SYSTEM: Sub-task results]\n\nResults body\n\n[/SYSTEM]",
  };
  function bundle(metas: DisplayMessage["cydoMetas"], eventRoutes = false) {
    return (
      <MessageListWithTaskLinks
        taskTid={1}
        getTaskEventHref={
          eventRoutes
            ? (tid, _task, event) => withQuestionEvent(`/task/${tid}`, event)
            : undefined
        }
        messages={[
          {
            id: "bundled-system",
            type: "user",
            uuid: "bundled-uuid",
            rawSource: { type: "user" },
            content: [{ type: "text", text: "Flattened text" }],
            cydoMetas: metas,
          },
        ]}
        blocks={new Map()}
        replacementEvents={new Map()}
        isProcessing={false}
        bandStatus=""
        onFork={() => {}}
      />
    );
  }

  it("renders two independent template boxes with one row and action owner", () => {
    const html = renderToString(bundle([first, second]));
    const doc = new DOMParser().parseFromString(html, "text/html");
    expect(doc.querySelectorAll(".message-wrapper")).toHaveLength(1);
    expect(doc.querySelectorAll(".message-actions")).toHaveLength(1);
    expect(doc.querySelectorAll(".view-source-btn")).toHaveLength(1);
    expect(
      doc.querySelectorAll(".message.user-message.multipart-user-message"),
    ).toHaveLength(1);
    const parts = doc.querySelectorAll(
      ".user-content-items > .user-content-item.system-user-message",
    );
    expect(parts).toHaveLength(2);
    for (const [index, meta] of [first, second].entries()) {
      const part = parts[index]!;
      expect(part.querySelector(".system-user-header")?.textContent).toBe(
        meta.label,
      );
      expect(
        part.querySelector(".system-user-body .user-text")?.textContent,
      ).toBe(meta.vars.message);
      expect(part.querySelector("details summary")?.textContent).toBe(
        "Full message",
      );
      expect(part.querySelector("details pre")?.textContent).toBe(meta.text);
    }
  });

  it("expands the label-only part independently", async () => {
    stubResizeObserver();
    const root = roots.create();
    roots.render(bundle([first, result]), root);
    const grid = root.querySelector(".user-content-items")!;
    expect(
      grid.querySelector(".result-divider.system-user-message")?.textContent,
    ).toBe(result.label);
    await act(() => {
      grid.querySelector<HTMLElement>(".result-divider")!.click();
    });
    expect(grid.querySelector(".system-user-expanded pre")?.textContent).toBe(
      result.text,
    );
    expect(
      grid.querySelector(".system-user-body .user-text")?.textContent,
    ).toBe(first.vars.message);
    expect(grid.querySelector("details")?.open).toBe(false);
  });

  it("uses the standalone template box and content text for a single part", () => {
    const html = renderToString(bundle([first]));
    const doc = new DOMParser().parseFromString(html, "text/html");
    expect(
      doc.querySelector(
        ".message-wrapper > .message.user-message.system-user-message details pre",
      )?.textContent,
    ).toBe("Flattened text");
    expect(doc.querySelector(".user-content-items")).toBeNull();
  });

  it.each([false, true])(
    "uses each system part's own event href when bundled=%s",
    (bundled) => {
      const question = {
        ...first,
        tid: 5,
        source_event: { qid: 42, event: "question_sent" },
      } as const;
      const answer = {
        ...result,
        tid: 6,
        source_event: { qid: 43, event: "answer_sent" },
      } as const;
      const doc = new DOMParser().parseFromString(
        renderToString(bundle(bundled ? [question, answer] : [question], true)),
        "text/html",
      );
      expect(
        Array.from(
          doc.querySelectorAll('[data-testid="system-message-task-link"]'),
          (link) => link.getAttribute("href"),
        ),
      ).toEqual([
        "/task/5?qid=42&event=question_sent",
        ...(bundled ? ["/task/6?qid=43&event=answer_sent"] : []),
      ]);
    },
  );

  it("links the task in template and divider labels without expanding the divider", async () => {
    stubResizeObserver();
    const root = roots.create();
    roots.render(
      bundle([
        { ...first, tid: 5 },
        { ...result, tid: 6 },
      ]),
      root,
    );

    const header = root.querySelector(".system-user-header")!;
    expect(
      header.querySelector('a.task-link.task-link-chip[href="/task/5"]'),
    ).not.toBeNull();
    expect(header.querySelector(".system-user-heading")?.textContent).toBe(
      first.label,
    );
    const reachedWindow = vi.fn();
    window.addEventListener("click", reachedWindow);
    try {
      const divider = root.querySelector(
        ".result-divider.system-user-message",
      )!;
      const chipSelector = 'a.task-link.task-link-chip[href="/task/6"]';
      const dividerChip =
        divider.querySelector<HTMLAnchorElement>(chipSelector)!;
      await act(() => {
        dividerChip
          .querySelector(".task-link-title")!
          .dispatchEvent(new MouseEvent("click", { bubbles: true }));
      });
      expect(reachedWindow).toHaveBeenCalledTimes(1);
      expect(root.querySelector(".system-user-expanded")).toBeNull();

      await act(() => {
        divider
          .querySelector(".system-user-heading")!
          .dispatchEvent(new MouseEvent("click", { bubbles: true }));
      });
      const expanded = root.querySelector(".system-user-expanded")!;
      await act(() => {
        expanded
          .querySelector(chipSelector)!
          .dispatchEvent(new MouseEvent("click", { bubbles: true }));
      });
      expect(reachedWindow).toHaveBeenCalledTimes(3);
      expect(root.querySelector(".system-user-expanded")).toBe(expanded);
    } finally {
      window.removeEventListener("click", reachedWindow);
    }

    const html = renderToString(bundle([first, result]));
    expect(html).not.toContain('data-testid="system-message-task-link"');
  });

  it("requires framed text on every bundled part", () => {
    expect(() =>
      renderToString(bundle([first, { label: second.label }])),
    ).toThrow("Missing text for a bundled system message");
  });
});
