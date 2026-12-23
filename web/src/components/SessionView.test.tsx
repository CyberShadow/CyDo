import { applyTaskDetails, taskStateFromCatalogRow } from "../taskFrames";
import { agentInfoEntry } from "../testFixtures/controlMessages";
import { canTaskActivateSuggestion } from "../taskProjections";
// @vitest-environment jsdom

import { serverEndpoints } from "../serverEndpoints";
import { createDraftImageUploads } from "../draftImageUploads";
import { structure } from "../test-support/structure";
import { BROWSE_ONLY_REASON } from "../browseOnly";
import { OverlayProvider } from "../overlay";
import { diskUsageView } from "../testFixtures/diskUsage";
import { testTaskActionRefusals } from "../testFixtures/taskActionRefusals";
import { options, type ComponentProps } from "preact";
import { act } from "preact/test-utils";
import { mockMultiRangeSelection } from "../test-support/multiRangeSelection";
import { ownedRoots } from "../test-support/preactAct";
import { configureTreeSitterAssets } from "../lib/treeSitterRuntime";
import { installedTreeSitterBytes } from "../test-support/treeSitterAssets";
import { TaskStore } from "../taskStore";
import { withTaskLinks } from "../test-support/taskLinks";
import {
  afterEach,
  beforeAll,
  beforeEach,
  describe,
  expect,
  it,
  onTestFinished,
  vi,
} from "vitest";
import renderToString from "preact-render-to-string";
import { reduceMessage } from "../sessionReducer";
import { resetTaskForHistoryReplay } from "../historyReplayReset";
import { makeTaskState, type TaskState } from "../types";
import {
  changeAgent,
  changeTaskType,
  existingTaskSettings,
  observeAgent,
  observeTaskType,
  settleAgent,
  settleTaskType,
} from "../existingTaskSettings";
import type { AgentInfoEntry } from "../protocol";
import { prepend } from "../composerModel";
import { createOrdinaryDraftStore } from "../ordinaryDraftStore";
import { replayInitialState, replayStream } from "../testing/replayStreams";

vi.hoisted(() => {
  vi.stubGlobal("CSS", {
    supports: () => false,
    escape: (value: string) => value,
  });
  vi.stubGlobal("matchMedia", () => ({
    matches: true,
    addEventListener() {},
    removeEventListener() {},
  }));
});

import { SessionView } from "./SessionView";

const roots = ownedRoots();

beforeAll(() => {
  configureTreeSitterAssets(installedTreeSitterBytes);
});

const draftImageUploads = createDraftImageUploads(() => new Promise(() => {}));

function modelDraftStore() {
  let text: string | undefined;
  const store = createOrdinaryDraftStore(
    () => text,
    (uuid, next) => {
      text = next;
      store.publish(uuid, false);
    },
  );
  return {
    ...store,
    prepend(uuid: string, prefix: string) {
      text = prepend(prefix, text ?? "");
      store.publish(uuid, true);
    },
  };
}

function session(
  state: Partial<TaskState> = {},
  exportMode = false,
  addToast?: ComponentProps<typeof SessionView>["addToast"],
  onBackgroundToolCall?: ComponentProps<
    typeof SessionView
  >["onBackgroundToolCall"],
  createdByTid?: number,
  props: Partial<
    Omit<ComponentProps<typeof SessionView>, "exportMode" | "draftImageUploads">
  > = {},
  tasks?: Map<string, TaskState>,
  store?: TaskStore,
) {
  const task = {
    ...makeTaskState(7),
    actionRefusals: testTaskActionRefusals,
    ...state,
  };
  return withTaskLinks(
    <OverlayProvider>
      <SessionView
        heicConversion={{ available: false }}
        getHeicConversion={() => ({ available: false })}
        uuid={task.uuid}
        createdByTid={createdByTid}
        connectionStatus="connected"
        tasksLoading={false}
        isActive={true}
        {...(exportMode
          ? ({ exportMode: true } as const)
          : { draftImageUploads })}
        addToast={addToast}
        onBackgroundToolCall={onBackgroundToolCall}
        onSend={() => true}
        canActivateSuggestion={(_uuid, fill) =>
          canTaskActivateSuggestion(task, fill)
        }
        onSetPaused={() => {}}
        onSetArchived={() => {}}
        onInterrupt={() => {}}
        onKill={() => {}}
        onCloseStdin={() => {}}
        onResume={() => {}}
        onFork={() => {}}
        onUndo={() => {}}
        onUndoConfirm={() => {}}
        onUndoDismiss={() => {}}
        onEditMessage={() => {}}
        onEditRawEvent={() => {}}
        ordinaryDraftStore={modelDraftStore()}
        onAskUserDraftEdit={() => {}}
        onAskUserDraftSave={() => {}}
        onAskUserResponse={() => {}}
        onPermissionDraftEdit={() => {}}
        onPermissionDraftSave={() => {}}
        onPermissionPromptResponse={() => {}}
        onPermissionPromptCancelTimeout={() => {}}
        theme="dark"
        onToggleTheme={() => {}}
        onToggleSidebar={() => {}}
        {...props}
      />
    </OverlayProvider>,
    { tasks: new Map([...(tasks ?? []), [task.uuid, task]]), store },
  );
}

it.each([false, true])(
  "shows the waking state in the transcript when a sleeping task is alive=%s",
  (alive) => {
    const root = document.createElement("div");
    root.innerHTML = renderToString(
      session(
        {
          historyLoaded: true,
          status: "sleeping",
          alive,
          conditionWait: {
            description: "Test marker is ready",
            command: "test -e ready",
            interval_seconds: 300,
            started_at: 1,
            blocking: false,
            check_count: 0,
            consecutive_errors: 0,
          },
        },
        false,
        undefined,
        undefined,
        undefined,
        {
          onCheckConditionWait: vi.fn(),
        },
      ),
    );
    const panel = root.querySelector(
      '.message-list [data-testid="condition-wait"]',
    );
    expect(panel).not.toBeNull();
    expect(panel?.querySelector('[role="status"]')?.textContent ?? null).toBe(
      alive ? "Waking…" : null,
    );
    const buttons = panel?.querySelectorAll<HTMLButtonElement>(
      "button.btn-background",
    );
    expect(Array.from(buttons ?? [], (button) => button.disabled)).toEqual([
      alive,
    ]);
    expect(panel?.textContent).toContain("every 5m");
    expect(panel?.textContent).not.toContain("deadline");
  },
);

it("disables condition wait controls while disconnected", () => {
  const root = document.createElement("div");
  root.innerHTML = renderToString(
    session(
      {
        historyLoaded: true,
        status: "sleeping",
        alive: false,
        conditionWait: {
          description: "Test marker is ready",
          command: "test -e ready",
          interval_seconds: 300,
          started_at: 1,
          blocking: false,
          check_count: 0,
          consecutive_errors: 0,
        },
      },
      false,
      undefined,
      undefined,
      undefined,
      {
        connectionStatus: "disconnected",
        onCheckConditionWait: vi.fn(),
      },
    ),
  );
  const buttons = root.querySelectorAll<HTMLButtonElement>(
    '[data-testid="condition-wait"] button.btn-background',
  );
  expect(Array.from(buttons, (button) => button.disabled)).toEqual([true]);
  expect(Array.from(buttons, (button) => button.title)).toEqual([
    "Disconnected",
  ]);
});

it("keeps task bar action slots in order as the session changes state", () => {
  const root = roots.create();
  const live = { alive: true, canKill: true, status: "alive" } as const;
  const stopped = { status: "completed" } as const;
  const cases: (Partial<TaskState> & { slots: string[] })[] = [
    { ...live, slots: ["Pause", "End", "Kill"] },
    { ...live, isProcessing: true, slots: ["Pause", "End", "Kill"] },
    { ...live, paused: true, slots: ["Pause", "End", "Kill"] },
    { ...live, paused: false, slots: ["Pause", "End", "Kill"] },
    { ...live, ending: true, slots: ["Pause", "End", "Kill"] },
    { ...stopped, paused: true, slots: ["Pause", "Resume", "Archive"] },
    { ...stopped, slots: ["Pause", "Resume", "Archive"] },
    { ...live, slots: ["Pause", "End", "Kill"] },
    { ...stopped, archived: true, slots: ["Pause", "Resume", "Unarchive"] },
    { ...stopped, archived: false, slots: ["Pause", "Resume", "Archive"] },
  ];

  for (const { slots, ...state } of cases) {
    const resumeRefusal = state.paused ? "Task is paused" : null;
    roots.render(
      session(
        {
          historyLoaded: true,
          ...state,
          actionRefusals: {
            ...testTaskActionRefusals,
            pause: state.alive ? null : "Task is not in flight",
            stop: state.paused
              ? "Task is paused"
              : state.ending
                ? "The session is already ending"
                : null,
            resume: resumeRefusal,
          },
        },
        false,
        undefined,
        undefined,
        undefined,
        { onSetPaused: vi.fn(), onSetArchived: vi.fn() },
      ),
      root,
    );
    const buttons = Array.from(
      root.querySelectorAll<HTMLButtonElement>(
        ".task-bar :is(.btn-banner-pause, .btn-banner-end, .btn-banner-resume, .btn-banner-stop, .btn-banner-archive)",
      ),
    );
    expect(buttons.map((button) => button.getAttribute("aria-label"))).toEqual(
      slots,
    );
    const [pause, sessionAction] = buttons;
    if (!state.alive && !state.paused)
      expect(pause).toMatchObject({
        disabled: true,
        title: "Task is not in flight",
      });
    if (state.ending) {
      expect(sessionAction).toMatchObject({ disabled: true });
      expect(sessionAction?.getAttribute("aria-pressed")).toBe("true");
    }
    if (!state.alive)
      expect(sessionAction).toMatchObject({
        disabled: state.paused === true,
        title: resumeRefusal ?? "Resume session",
      });
  }
});

it("keeps End disabled with the agent's refusal across pause and unpause", () => {
  const root = roots.create();
  const stop = "This agent does not support ending sessions";
  for (const paused of [false, true, false]) {
    roots.render(
      session({
        alive: true,
        paused,
        actionRefusals: { ...testTaskActionRefusals, stop },
      }),
      root,
    );
    expect(root.querySelector(".btn-banner-end")).toMatchObject({
      disabled: true,
      title: stop,
    });
  }
});

it("shows the owning task's pause reason on the virtual task Archive button", () => {
  const root = roots.create();
  const archive = "The owning task is paused";
  roots.render(
    session(
      {
        resourceKind: "codex_thread",
        historyLoaded: true,
        actionRefusals: { ...testTaskActionRefusals, archive },
      },
      false,
      undefined,
      undefined,
      undefined,
      { onSetArchived: vi.fn() },
    ),
    root,
  );
  expect(root.querySelector(".btn-banner-archive")).toMatchObject({
    disabled: true,
    title: archive,
  });
});

it("shows a refused composer Interrupt only during processing", () => {
  const root = roots.create();
  const interrupt = "This agent does not support interrupting";
  for (const isProcessing of [false, true, false]) {
    roots.render(
      session({
        alive: true,
        isProcessing,
        historyLoaded: true,
        actionRefusals: { ...testTaskActionRefusals, interrupt },
      }),
      root,
    );
    const button = root.querySelector(".btn-stop");
    if (isProcessing)
      expect(button).toMatchObject({ disabled: true, title: interrupt });
    else expect(button).toBeNull();
  }
});

it("keeps Interrupt visible with the session refusal while ending", () => {
  const root = roots.create();
  const interrupt = "The session is not running";
  roots.render(
    session({
      alive: true,
      ending: true,
      isProcessing: true,
      historyLoaded: true,
      actionRefusals: { ...testTaskActionRefusals, interrupt },
    }),
    root,
  );
  expect(root.querySelector(".btn-stop")).toMatchObject({
    disabled: true,
    title: interrupt,
  });
});

it("keeps a paused task's draft editable and blocks Send until unpause", async () => {
  const root = roots.create();
  const onSend = vi.fn(() => true);
  const ordinaryDraftStore = modelDraftStore();
  const task = {
    ...makeTaskState(7),
    alive: true,
    isProcessing: true,
    historyLoaded: true,
  };
  const display = (paused: boolean) => {
    roots.render(
      session(
        {
          ...task,
          paused,
          canKill: true,
          actionRefusals: {
            ...testTaskActionRefusals,
            send: paused ? "Task is paused" : null,
            stop: paused ? "Task is paused" : null,
            interrupt: paused ? "Task is paused" : null,
            archive: paused ? "Task is paused" : null,
            overrides: paused ? "Task is paused" : null,
          },
        },
        false,
        undefined,
        undefined,
        undefined,
        { onSend, ordinaryDraftStore },
      ),
      root,
    );
  };

  display(true);
  expect(
    root.querySelector(".btn-banner-stop")?.getAttribute("aria-label"),
  ).toBe("Kill");
  const end = root.querySelector<HTMLButtonElement>(".btn-banner-end")!;
  expect(end.disabled).toBe(true);
  expect(end.title).toBe("Task is paused");
  const draft = root.querySelector<HTMLTextAreaElement>(".input-textarea")!;
  expect(draft.disabled).toBe(false);
  expect(draft.readOnly).toBe(false);
  await act(() => {
    draft.value = "Draft written during pause";
    draft.dispatchEvent(new Event("input", { bubbles: true }));
  });

  const send = root.querySelector<HTMLButtonElement>(".btn-send")!;
  expect(send.disabled).toBe(true);
  expect(send.title).toBe("Task is paused");
  const pressEnter = () =>
    act(() => {
      draft.dispatchEvent(
        new KeyboardEvent("keydown", {
          key: "Enter",
          bubbles: true,
          cancelable: true,
        }),
      );
    });
  expect(draft.value).toBe("Draft written during pause");
  await pressEnter();
  expect(onSend).not.toHaveBeenCalled();

  display(false);
  expect(end.disabled).toBe(false);
  expect(end.title).toBe("End session gracefully (Ctrl+Shift+E)");
  expect(send.title).toBe("");
  expect(send.disabled).toBe(false);
  await pressEnter();
  expect(onSend).toHaveBeenCalledExactlyOnceWith(
    task.uuid,
    "Draft written during pause",
    [],
  );
});

it.each([
  { retained: false, paused: false, label: "Send" },
  { retained: true, paused: false, label: "Loading session…" },
  { retained: false, paused: true, label: "Paused" },
  { retained: true, paused: true, label: "Paused" },
])(
  "shows $label during replay with retained history=$retained and paused=$paused",
  ({ retained, paused, label }) => {
    const root = roots.create();
    roots.render(
      session({
        alive: true,
        paused,
        actionRefusals: {
          ...testTaskActionRefusals,
          send: paused ? "Task is paused" : null,
        },
        everLoaded: true,
        historyLoaded: false,
        historyRequests: ["replace"],
        messages: retained
          ? [{ id: "prior", type: "user", content: [], seq: 1 }]
          : [],
      }),
      root,
    );

    expect(root.querySelector(".session-loading")?.textContent).toBe(
      retained ? undefined : "Loading session…",
    );
    const send = root.querySelector<HTMLButtonElement>(".btn-send")!;
    expect(send.disabled).toBe(true);
    expect(send.textContent).toBe(label);
  },
);

it("keeps Send available during a Copilot turn", async () => {
  const root = roots.create();
  roots.render(
    session({
      driver: "copilot",
      alive: true,
      isProcessing: true,
      turnWorking: true,
      historyLoaded: true,
    }),
    root,
  );
  const draft = root.querySelector<HTMLTextAreaElement>(".input-textarea")!;
  await act(() => {
    draft.value = "queue this behind the current turn";
    draft.dispatchEvent(new Event("input", { bubbles: true }));
  });
  expect(root.querySelector<HTMLButtonElement>(".btn-send")?.disabled).toBe(
    false,
  );
});

it.each([
  {
    scenario: "a turn on an agent with steering",
    isProcessing: true,
    supportsSteering: true,
    placeholder: "Type a steering message...",
  },
  {
    scenario: "a turn on an agent without steering",
    isProcessing: true,
    supportsSteering: false,
    placeholder: "Type a message...",
  },
  {
    scenario: "an idle agent with steering",
    isProcessing: false,
    supportsSteering: true,
    placeholder: "Type a message...",
  },
])(
  "shows the expected composer placeholder for $scenario",
  ({ isProcessing, supportsSteering, placeholder }) => {
    const root = roots.create();
    const agent = agentInfoEntry({
      name: "work",
      driver: "claude",
      availability: "available",
      supports_steering: supportsSteering,
    });
    roots.render(
      session(
        {
          agentName: agent.name,
          driver: agent.driver,
          alive: true,
          isProcessing,
          turnWorking: isProcessing,
          historyLoaded: true,
        },
        false,
        undefined,
        undefined,
        undefined,
        { settingsAgent: agent },
      ),
      root,
    );

    expect(
      root.querySelector<HTMLTextAreaElement>(".input-textarea")?.placeholder,
    ).toBe(placeholder);
  },
);

it("shows a paused status band during an in-flight turn", () => {
  const root = roots.create();
  roots.render(
    session({
      alive: true,
      isProcessing: true,
      turnWorking: true,
      paused: true,
      historyLoaded: true,
    }),
    root,
  );

  expect(root.querySelector(".status-band")?.getAttribute("data-status")).toBe(
    "paused",
  );
});

it.each([
  [{ alive: true, endRequested: true, ending: false }, "end-requested"],
  [{ alive: false, paused: true }, "paused-no-process"],
] as const)("shows the task state %j as a %s status band", (state, status) => {
  const root = roots.create();
  roots.render(
    session({
      ...state,
      historyLoaded: true,
      messages: [{ id: "prompt", type: "user", content: [], seq: 1 }],
    }),
    root,
  );

  expect(root.querySelector(".status-band")?.getAttribute("data-status")).toBe(
    status,
  );
});

it.each([
  "loaded selection during replay",
  "missing identity in the expansion",
  "loaded selection after replay",
  "unloaded selection after replay",
  "history reset after replay",
  "live removal after replay",
  "a failed request followed by transcript expansion",
])("resolves a pending overview jump after %s", async (action) => {
  const matchMedia = window.matchMedia;
  const desktopOverview = vi
    .spyOn(window, "matchMedia")
    .mockImplementation((query) =>
      Object.assign(matchMedia(query), {
        matches: query !== "(max-width: 768px)",
      }),
    );
  const scrollDescriptor = Object.getOwnPropertyDescriptor(
    Element.prototype,
    "scrollIntoView",
  );
  const scrollTargets: (string | null)[] = [];
  function scroll(this: Element) {
    scrollTargets.push(this.getAttribute("data-outline-key"));
  }
  Object.defineProperty(Element.prototype, "scrollIntoView", {
    configurable: true,
    value: scroll,
  });
  onTestFinished(() => {
    desktopOverview.mockRestore();
    if (scrollDescriptor)
      Object.defineProperty(
        Element.prototype,
        "scrollIntoView",
        scrollDescriptor,
      );
    else Reflect.deleteProperty(Element.prototype, "scrollIntoView");
  });

  const root = roots.create();
  const store = new TaskStore();
  const uuid = crypto.randomUUID();
  const onExpandHistory = vi.fn(() => {
    const task = store.getTask(uuid)!;
    store.publish([[uuid, { ...task, historyRequests: ["expand"] }]], "always");
  });
  const latest = {
    id: "latest",
    type: "user" as const,
    seq: 10,
    content: [{ type: "text" as const, text: "Latest prompt" }],
  };
  const earlier = {
    ...latest,
    id: "earlier",
    seq: 4,
    content: [{ type: "text" as const, text: "Earlier prompt" }],
  };
  const oldest = {
    ...latest,
    id: "oldest",
    seq: 1,
    content: [{ type: "text" as const, text: "Oldest prompt" }],
  };
  const prefix = [oldest, earlier].map((message) => ({
    origin: message.seq,
    kind: "user" as const,
    text: message.content[0]!.text,
    label_is_preview: false,
    markdown: false,
    steering: false,
    synthetic: false,
  }));
  roots.render(
    session(
      {
        uuid,
        historyLoaded: true,
        historyLength: 20,
        historyWindowStart: 10,
        messages: [latest],
        outlinePrefix: prefix,
      },
      false,
      undefined,
      undefined,
      undefined,
      { outlineOpen: true, onCloseOutline: vi.fn(), onExpandHistory },
      undefined,
      store,
    ),
    root,
  );

  const overview = root.querySelector('[aria-label="Conversation overview"]')!;
  const entry = (title: string) =>
    overview.querySelector<HTMLButtonElement>(`button[title="${title}"]`)!;
  await act(() => {
    entry("Earlier prompt").click();
  });
  expect(onExpandHistory).toHaveBeenCalledExactlyOnceWith(7, 16, 5);
  expect(entry("Earlier prompt").disabled).toBe(true);
  const publish = (update: Partial<TaskState>) => {
    store.publish([[uuid, { ...store.getTask(uuid)!, ...update }]], "always");
  };
  const finishExpansion = (identitySurvives: boolean) => {
    publish({
      historyRequests: [],
      historyWindowStart: 4,
      messages: [{ ...earlier, seq: identitySurvives ? 4 : 7 }, latest],
      outlinePrefix: prefix.slice(0, 1),
    });
  };

  if (action === "loaded selection during replay") {
    await act(() => {
      entry("Latest prompt").click();
    });
    await act(() => {
      finishExpansion(true);
    });
    expect(scrollTargets).toEqual(["latest"]);
    return;
  }
  if (action === "missing identity in the expansion") {
    await act(() => {
      finishExpansion(false);
    });
    expect(entry("Earlier prompt").disabled).toBe(false);
    expect(scrollTargets).toEqual([]);
    return;
  }

  await act(() => {
    // Hold Preact's passive scheduler while committing the expansion,
    // then apply the next action before releasing the deferred scroll.
    // eslint-disable-next-line @typescript-eslint/unbound-method
    const { debounceRendering, requestAnimationFrame } = options;
    const renders: (() => void)[] = [];
    const effects: (() => void)[] = [];
    options.debounceRendering = (flush) => renders.push(flush);
    options.requestAnimationFrame = (flush) => effects.push(flush);
    const flushRenders = () => {
      while (renders.length) renders.shift()!();
    };
    try {
      if (action === "a failed request followed by transcript expansion") {
        publish({ historyRequests: [] });
        publish({ historyRequests: ["expand"] });
      }
      finishExpansion(true);
      flushRenders();
      expect(root.querySelector('[data-outline-key="earlier"]')).not.toBeNull();
      expect(entry("Earlier prompt").disabled).toBe(false);
      expect(effects.length).toBeGreaterThan(0);
      expect(scrollTargets).toEqual([]);

      switch (action) {
        case "loaded selection after replay":
          entry("Latest prompt").click();
          break;
        case "unloaded selection after replay":
          entry("Oldest prompt").click();
          expect(onExpandHistory).toHaveBeenLastCalledWith(7, 19, 2);
          break;
        case "history reset after replay":
          publish({
            historyLoaded: false,
            messageIdEpoch: 1,
            outlinePrefix: [],
            messages: [],
          });
          break;
        case "live removal after replay":
          publish({ messages: [latest] });
          break;
      }
      flushRenders();
      for (const flush of effects) flush();
      effects.length = 0;
      flushRenders();
    } finally {
      options.debounceRendering = debounceRendering;
      options.requestAnimationFrame = requestAnimationFrame;
      for (const flush of effects) requestAnimationFrame!(flush);
    }
  });
  expect(scrollTargets).toEqual(
    action === "loaded selection after replay" ? ["latest"] : [],
  );
  if (action === "unloaded selection after replay") {
    await act(() => {
      publish({
        historyRequests: [],
        historyWindowStart: 1,
        messages: [oldest, earlier, latest],
        outlinePrefix: [],
      });
    });
    expect(scrollTargets).toEqual(["oldest"]);
  }
});

it("hides stale overview entries during replacement replay", ({
  onTestFinished,
}) => {
  const matchMedia = window.matchMedia;
  const desktopOverview = vi
    .spyOn(window, "matchMedia")
    .mockImplementation((query) =>
      Object.assign(matchMedia(query), {
        matches: query !== "(max-width: 768px)",
      }),
    );
  onTestFinished(() => {
    desktopOverview.mockRestore();
  });

  function transcript(seed: number) {
    let task = replayInitialState("claude");
    for (const op of replayStream("claude", seed)) {
      if (op.kind !== "event") continue;
      task = reduceMessage(task, op.event, op.seq, op.ts, op.refs);
      if (op.event.type === "turn/stop") return task;
    }
    return expect.unreachable("The replay stream must complete its first turn");
  }

  const root = roots.create();
  const display = (task: Partial<TaskState>) => {
    roots.render(
      session(task, false, undefined, undefined, undefined, {
        outlineOpen: true,
        onCloseOutline: vi.fn(),
      }),
      root,
    );
    return root.querySelector('[aria-label="Conversation overview"]')!;
  };
  const entries = (overview: Element) =>
    Array.from(
      overview.querySelectorAll<HTMLButtonElement>("ol button"),
      (button) => button.title,
    );

  const previous = transcript(1);
  expect(entries(display({ ...previous, historyLoaded: true }))).toContain(
    "Generated text 1015568748 delta",
  );

  const loading = display({
    ...previous,
    historyLoaded: false,
    historyRequests: ["replace"],
  });
  expect(entries(loading)).toEqual([]);
  expect(loading.querySelector('[role="status"]')?.textContent.trim()).toBe(
    "Loading conversation…",
  );

  const failed = display({ ...previous, historyLoaded: false });
  expect(entries(failed)).toEqual([]);
  expect(failed.querySelector('[role="status"]')).toBeNull();

  const published = display({ ...transcript(2), historyLoaded: true });
  expect(published.querySelector('[role="status"]')).toBeNull();
  expect(entries(published)).toEqual([
    "replay",
    "steering",
    "removed",
    "queued",
    "Generated text 1017233273",
    "Generated text 1017233273 delta",
  ]);
});

it("disables importing a browse-only session", () => {
  const root = roots.create();
  roots.render(
    session({ status: "importable", historyLoaded: true, browseOnly: true }),
    root,
  );

  const button = root.querySelector<HTMLButtonElement>(".resume-bar button");
  expect(button?.textContent).toBe("Import Session");
  expect(button?.disabled).toBe(true);
  expect(root.querySelector(".resume-bar")?.textContent).toContain(
    "No configured workspace can import this session.",
  );
});

it.each([true, false])(
  "controls the composer and Resume for a stopped task with browseOnly=%s",
  (browseOnly) => {
    const root = roots.create();
    roots.render(
      session({
        status: "completed",
        resumable: true,
        historyLoaded: true,
        browseOnly,
        actionRefusals: {
          ...testTaskActionRefusals,
          resume: browseOnly ? "This session is outside your workspace" : null,
        },
      }),
      root,
    );

    const button = root.querySelector<HTMLButtonElement>(".btn-banner-resume");
    expect(button?.getAttribute("aria-label")).toBe("Resume");
    expect(button?.disabled).toBe(browseOnly);
    if (browseOnly) {
      expect(button?.title).toBe("This session is outside your workspace");
      expect(root.querySelector(".input-textarea")).toBeNull();
      expect(root.querySelector(".resume-bar")?.textContent).toContain(
        BROWSE_ONLY_REASON,
      );
    } else {
      expect(root.querySelector(".input-textarea")).not.toBeNull();
    }
  },
);

const history: Partial<TaskState> = {
  status: "completed",
  historyLoaded: true,
  messages: [{ id: "prompt", type: "user", content: [], seq: 1 }],
  replacementEvents: new Map([
    [
      1,
      {
        type: "item/started",
        item_id: "prompt",
        item_type: "user_message",
        history_boundary: { anchor: "before:turn", kind: "user" },
      },
    ],
  ]),
  historyOperations: { fork: { first_user: "jsonl" }, undo: {} },
};

it.each([
  ["fork", ".fork-btn"],
  ["undo", ".undo-btn"],
  ["edit_message", ".edit-btn"],
] as const)(
  "hides the per-message %s action when refused",
  (action, selector) => {
    const root = roots.create();
    for (const refused of [false, true]) {
      roots.render(
        session({
          ...history,
          paused: refused,
          historyOperations: {
            fork: { first_user: "jsonl" },
            undo: { first_user: "jsonl" },
          },
          actionRefusals: {
            ...testTaskActionRefusals,
            [action]: refused ? "Task is paused" : null,
          },
        }),
        root,
      );
      expect(root.querySelectorAll(`#msg-prompt ${selector}`)).toHaveLength(
        refused ? 0 : 1,
      );
    }
  },
);

it("disables forking a browse-only task", () => {
  const root = roots.create();
  roots.render(session({ ...history, browseOnly: true }), root);

  const button = root.querySelector<HTMLButtonElement>(
    'button[aria-label="Fork session after this point"]',
  );
  expect(button?.disabled).toBe(true);
  expect(button?.title).toBe(BROWSE_ONLY_REASON);
});

it.each([
  [
    { total: 3, failedBackup: 1 },
    "Files partly restored: 3 files left unchanged — 1 because a backup failed, 2 for link safety or an unreadable backup.",
  ],
  [
    { total: 1, failedBackup: 1 },
    "Files partly restored: 1 file left unchanged because a backup failed.",
  ],
  [
    { total: 2, failedBackup: 0 },
    "Files partly restored: 2 files left unchanged for link safety or an unreadable backup.",
  ],
  [
    { total: 2 },
    "Files partly restored: 2 files left unchanged because a backup failed or for link safety.",
  ],
] as const)("shows a file undo warning for %j", (skipped, wording) => {
  const output = "Files rewound to state at message checkpoint";
  const root = roots.create();
  roots.render(session({ undoResult: { output, skipped } }), root);

  const banner = root.querySelector(
    '.undo-result-banner.undo-result-warning[role="alert"]',
  );
  expect(banner?.textContent.replace(output, "").trim()).toBe(wording);
  expect(banner?.textContent).toContain(output);
});

it("shows a clean file undo result without warning styling", () => {
  const output = "Files rewound to state at message checkpoint";
  const root = roots.create();
  roots.render(session({ undoResult: { output } }), root);

  const banner = root.querySelector(".undo-result-banner");
  expect(banner?.textContent).toBe(output);
  expect(banner?.classList.contains("undo-result-warning")).toBe(false);
});

it("allows only file undo in a browse-only task", () => {
  const scrollIntoView = Object.getOwnPropertyDescriptor(
    Element.prototype,
    "scrollIntoView",
  );
  Object.defineProperty(Element.prototype, "scrollIntoView", {
    configurable: true,
    value: vi.fn(),
  });
  const root = roots.create();
  try {
    roots.render(
      session({
        ...history,
        browseOnly: true,
        historyOperations: { fork: {}, undo: { first_user: "jsonl" } },
        undoPending: {
          anchor: "before:turn",
          kind: "history_entries",
          scope: "preview-scope",
          retainsPrompt: false,
          messagesRemoved: 1,
          canRevertFiles: true,
        },
      }),
      root,
    );

    const items = root.querySelectorAll<HTMLButtonElement>(".undo-menu button");
    expect(
      Array.from(items, (button) => [
        button.firstChild?.textContent,
        button.disabled,
      ]),
    ).toEqual([
      ["Undo conversation", true],
      ["Undo conversation + files", true],
      ["Undo files only", false],
    ]);
  } finally {
    if (scrollIntoView)
      Object.defineProperty(
        Element.prototype,
        "scrollIntoView",
        scrollIntoView,
      );
    else Reflect.deleteProperty(Element.prototype, "scrollIntoView");
  }
});

it("requires the unsend capability to remove a live Claude message from the queue", async () => {
  const root = roots.create();
  const onUnsend = vi.fn();
  const nonce = "queued-prompt";
  const display = (unsend: boolean) => {
    roots.render(
      session(
        {
          alive: true,
          historyLoaded: true,
          driver: "claude",
          actionRefusals: {
            ...testTaskActionRefusals,
            unsend: unsend ? null : "Unsend is unavailable",
          },
          messages: [
            {
              id: nonce,
              type: "user",
              content: [{ type: "text", text: "Queued prompt" }],
              nonce,
              isProvisional: true,
              ackState: 3,
            },
          ],
        },
        false,
        undefined,
        undefined,
        undefined,
        { onUnsend },
      ),
      root,
    );
  };
  const remove = () =>
    root.querySelector<HTMLButtonElement>(
      'button[aria-label="Un-send this queued message, restoring it to the composer"]',
    );

  display(false);
  expect(root.textContent).toContain("Queued prompt");
  expect(remove()).toBeNull();

  display(true);
  await act(() => {
    remove()!.click();
  });
  expect(onUnsend).toHaveBeenCalledExactlyOnceWith(7, nonce);
});

describe("Send now", () => {
  const nonce = "native-queued-item";
  const queuedTask: Partial<TaskState> = {
    alive: true,
    historyLoaded: true,
    driver: "claude",
    actionRefusals: { ...testTaskActionRefusals, send_now: null },
    messages: [
      {
        id: nonce,
        type: "user",
        content: [{ type: "text", text: "Native queued prompt" }],
        nonce,
        isProvisional: true,
        ackState: 3,
      },
    ],
  };

  function showSendNow() {
    const root = roots.create();
    const onSendNow = vi.fn();
    const display = (
      state: Partial<TaskState> = {},
      pendingSendNow = new Set<string>(),
    ) => {
      roots.render(
        session(
          { ...queuedTask, ...state },
          false,
          undefined,
          undefined,
          undefined,
          { onSendNow, pendingSendNow },
        ),
        root,
      );
    };
    const button = () =>
      root.querySelector<HTMLButtonElement>("button.send-now-btn");
    return { root, display, button, onSendNow };
  }

  it.each<{ state: Partial<TaskState>; reason: string; prompt: string }>([
    {
      reason: "the capability is unavailable",
      state: {
        actionRefusals: {
          ...testTaskActionRefusals,
          send_now: "This agent does not support sending queued messages now",
        },
      },
      prompt: "Native queued prompt",
    },
    {
      reason: "actions are paused",
      state: {
        actionRefusals: {
          ...testTaskActionRefusals,
          send_now: "Task is paused",
        },
      },
      prompt: "Native queued prompt",
    },
    {
      reason: "the task has stopped",
      state: {
        alive: false,
        actionRefusals: {
          ...testTaskActionRefusals,
          send_now: "The owning session is not running",
        },
      },
      prompt: "Native queued prompt",
    },
    {
      reason: "the message is still in the server outbox",
      state: {
        messages: [],
        outbox: [
          { id: nonce, text: "Outbox prompt", images: [], state: "queued" },
        ],
      },
      prompt: "Outbox prompt",
    },
  ])("hides Send now when $reason", ({ state, prompt }) => {
    const { display, root, button } = showSendNow();
    display(state);
    expect(root.textContent).toContain(prompt);
    expect(button()).toBeNull();
  });

  it("sends the task ID and queued row nonce on click", async () => {
    const { display, button, onSendNow } = showSendNow();
    display();
    expect(button()).not.toBeNull();
    await act(() => {
      button()!.click();
    });
    expect(onSendNow).toHaveBeenCalledExactlyOnceWith(7, nonce);
  });

  it("disables the queued row action while Send now is pending", async () => {
    const { display, button, onSendNow } = showSendNow();
    display();
    expect(button()?.disabled).toBe(false);

    display({}, new Set([`7:${nonce}`]));
    expect(button()?.disabled).toBe(true);
    expect(button()?.getAttribute("aria-busy")).toBe("true");
    await act(() => {
      button()!.click();
    });
    expect(onSendNow).not.toHaveBeenCalled();

    display();
    expect(button()?.disabled).toBe(false);
    expect(button()?.getAttribute("aria-busy")).toBeNull();
  });
});

const deniedReadId = "denied-read";
const deniedReadTask: Partial<TaskState> = {
  alive: true,
  inputState: "ready",
  historyLoaded: true,
  driver: "claude",
  messages: [
    {
      id: "denied-message",
      type: "assistant",
      content: [],
      blockIds: [deniedReadId],
      streaming: false,
    },
  ],
  blocks: new Map([
    [
      deniedReadId,
      {
        itemId: deniedReadId,
        type: "tool_use",
        name: "Read",
        driver: "claude",
        text: "",
        input: { file_path: "/sample/read.txt" },
        completed: true,
        creationOrder: 0,
        denial: { by: "classifier" },
      },
    ],
  ]),
};

it("requires the approve_retry capability to retry a denied tool call", async () => {
  const root = roots.create();
  const onApproveRetry = vi.fn();
  const display = (approve_retry: boolean) => {
    roots.render(
      session(
        {
          ...deniedReadTask,
          actionRefusals: {
            ...testTaskActionRefusals,
            approve_retry: approve_retry
              ? null
              : "Retry approval is unavailable",
          },
        },
        false,
        undefined,
        undefined,
        undefined,
        { onApproveRetry },
      ),
      root,
    );
  };
  const approve = () =>
    [...root.querySelectorAll("button")].find(
      (button) => button.textContent === "Approve & retry",
    );

  display(false);
  expect(root.querySelector(".tool-denial")).not.toBeNull();
  expect(approve()).toBeUndefined();

  display(true);
  await act(() => {
    approve()!.click();
  });
  expect(onApproveRetry).toHaveBeenCalledExactlyOnceWith(7, "Read", {
    file_path: "/sample/read.txt",
  });
});

it.each([
  { name: "admitted", browseOnly: false, paused: false, approve_retry: null },
  {
    name: "browse-only",
    showDisabled: true,
    browseOnly: true,
    paused: false,
    approve_retry:
      "Tasks cannot be started for projects outside their configured workspace. Add or update a workspace in config.yaml.",
  },
  {
    name: "browse-only during a model switch",
    browseOnly: true,
    showDisabled: true,
    paused: false,
    inputState: "busy" as const,
    approve_retry:
      "Tasks cannot be started for projects outside their configured workspace. Add or update a workspace in config.yaml.",
  },
  {
    name: "paused",
    browseOnly: false,
    paused: true,
    approve_retry: "Task is paused",
  },
  {
    name: "browse-only and paused",
    browseOnly: true,
    paused: true,
    approve_retry: "Task is paused",
  },
  {
    name: "browse-only without a writable session",
    browseOnly: true,
    paused: false,
    inputState: "stopped" as const,
    alive: false,
    approve_retry: "The session is not running",
  },
  {
    name: "browse-only with an unavailable agent",
    browseOnly: true,
    paused: false,
    respond: "The selected agent is unavailable",
    approve_retry: "The selected agent is unavailable",
  },
])(
  "shows the tool denial and respects Approve admission when $name",
  async ({
    browseOnly,
    paused,
    approve_retry,
    showDisabled,
    inputState,
    alive,
    respond,
  }) => {
    const root = roots.create();
    const onApproveRetry = vi.fn();
    roots.render(
      session(
        {
          ...deniedReadTask,
          browseOnly,
          paused,
          inputState: inputState ?? "ready",
          alive: alive ?? true,
          actionRefusals: {
            ...testTaskActionRefusals,
            respond: respond ?? null,
            approve_retry,
          },
        },
        false,
        undefined,
        undefined,
        undefined,
        { onApproveRetry },
      ),
      root,
    );

    expect(root.querySelector(".tool-denial")?.textContent).toContain(
      "Blocked by the auto mode classifier",
    );
    const button = root.querySelector<HTMLButtonElement>(".approve-retry-btn");
    if (approve_retry === null) {
      expect(button).toMatchObject({ disabled: false });
      await act(() => {
        button!.click();
      });
      expect(onApproveRetry).toHaveBeenCalledExactlyOnceWith(7, "Read", {
        file_path: "/sample/read.txt",
      });
    } else {
      if (showDisabled) {
        expect(button).toMatchObject({ disabled: true, title: approve_retry });
      } else {
        expect(button).toBeNull();
      }
      expect(onApproveRetry).not.toHaveBeenCalled();
    }
  },
);

it.each([
  { sessionId: "native-thread-alpha", expected: ["native-thread-alpha"] },
  { sessionId: "", expected: [] },
])(
  "shows a Session ID row only for an assigned ID on an idle task ($sessionId)",
  ({ sessionId, expected }) => {
    const root = roots.create();
    roots.render(
      session(
        {
          alive: false,
          sessionInfo: null,
          agent_session_id: sessionId,
        },
        false,
        undefined,
        undefined,
        undefined,
        { initiallyOpenSettings: true },
      ),
      root,
    );

    const info = root.querySelector(".task-panel-info")!;
    const values = [...info.querySelectorAll("dt")]
      .filter((label) => label.textContent === "Session ID")
      .map((label) => label.nextElementSibling?.textContent);
    expect(values).toEqual(expected);
  },
);

it("shows the pool assignment label until the task has a concrete agent", () => {
  const root = roots.create();
  const member = agentInfoEntry({
    name: "member",
    driver: "claude",
    supports_steering: true,
    availability: "available" as const,
    display_name: "Work",
  });
  const pool: AgentInfoEntry = agentInfoEntry({
    name: "rotation",
    supports_steering: true,
    driver: "claude",
    availability: "available" as const,
    display_name: "Rotation",
    pool_members: ["member", "personal"],
    pool_strategy: "round_robin",
  });
  const display = (agent: AgentInfoEntry, task: Partial<TaskState> = {}) => {
    roots.render(
      session(
        { agentName: agent.name, configuredDriver: agent.driver, ...task },
        false,
        undefined,
        undefined,
        undefined,
        {
          initiallyOpenSettings: true,
          settingsAgent: agent,
          agentDisplayName: agent.display_name,
        },
      ),
      root,
    );
  };
  const chip = () => root.querySelector(".task-bar-agent");
  const infoAgent = () =>
    [...root.querySelectorAll(".task-panel-info dt")].find(
      (label) => label.textContent === "Agent",
    )?.nextElementSibling?.textContent;

  display(pool);
  const label = "Rotation (pool, assigned at first message)";
  expect(chip()?.getAttribute("title")).toBe(label);
  expect(chip()?.querySelector(".task-bar-agent-name")?.textContent).toBe(
    "Rotation",
  );
  expect(chip()?.querySelector(".task-bar-pool-marker-full")?.textContent).toBe(
    "(pool, assigned at first message)",
  );
  expect(
    chip()?.querySelector(".task-bar-pool-marker-compact")?.textContent,
  ).toBe("Pool · 1st message");
  expect(chip()?.getAttribute("data-driver")).toBe("claude");
  expect(infoAgent()).toBe(label);

  display(pool, { agentBound: true, configuredDriver: "codex" });
  expect(chip()?.textContent).toBe("rotation");
  expect(chip()?.hasAttribute("data-driver")).toBe(false);
  expect(chip()?.querySelector(".task-bar-pool-marker")).toBeNull();
  expect(infoAgent()).toBe("rotation");

  display(member);
  expect(chip()?.textContent).toBe("member");
  expect(chip()?.querySelector(".task-bar-pool-marker")).toBeNull();
  expect(infoAgent()).toBe("member (Work)");
});

it("hides the welcome panel until the outbox is empty again", async () => {
  const root = roots.create();
  const store = new TaskStore();
  const uuid = crypto.randomUUID();
  await act(() => {
    roots.render(
      session(
        { uuid, historyLoaded: true },
        false,
        undefined,
        undefined,
        undefined,
        {},
        undefined,
        store,
      ),
      root,
    );
  });
  const task = store.getTask(uuid)!;
  expect(root.querySelector(".welcome-prompt")).not.toBeNull();

  await act(() => {
    store.publish(
      [
        [
          uuid,
          {
            ...task,
            inputState: "starting",
            outbox: [
              {
                id: "sealed",
                text: "Shared pending message",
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
  expect(root.querySelector(".user-message")?.textContent).toContain(
    "Shared pending message",
  );
  expect(root.querySelector(".welcome-prompt")).toBeNull();

  await act(() => {
    store.publish([[uuid, task]], "always");
  });
  expect(root.querySelector(".user-message")).toBeNull();
  expect(root.querySelector(".welcome-prompt")).not.toBeNull();
});

it("shows the status frame in place of welcome for a task with no messages", async () => {
  const root = roots.create();
  await act(() => {
    roots.render(
      session({
        historyLoaded: true,
        messages: [],
        statusFile: {
          path: "/tasks/7/STATUS.md",
          text: "## Ready for review",
          problem: null,
        },
      }),
      root,
    );
  });

  expect(root.querySelector(".welcome-prompt")).toBeNull();
  expect(
    root.querySelector('.message-list [data-testid="task-status"] h2')
      ?.textContent,
  ).toBe("Ready for review");
});

it("recalls a queued outbox item by task and item ID", async () => {
  const root = roots.create();
  const onRecall = vi.fn();
  await act(() => {
    roots.render(
      session(
        {
          historyLoaded: true,
          inputState: "busy",
          outbox: [
            {
              id: "queued-item",
              text: "Queued prompt",
              images: [],
              state: "queued",
            },
            {
              id: "sending-item",
              text: "Sending prompt",
              images: [],
              state: "sending",
            },
          ],
        },
        false,
        undefined,
        undefined,
        undefined,
        { onRecall },
      ),
      root,
    );
  });

  const recall = root.querySelectorAll<HTMLButtonElement>(
    '.message-actions button[aria-label="Return to composer"]',
  );
  expect(recall).toHaveLength(1);
  await act(() => {
    recall[0]!.click();
  });
  expect(onRecall).toHaveBeenCalledExactlyOnceWith(7, "queued-item");
});

it("keeps the model draft when AskUser releases the composer", async () => {
  const root = roots.create();
  const task = { ...makeTaskState(7), alive: true, historyLoaded: true };
  const ordinaryDraftStore = modelDraftStore();
  const display = (patch: Partial<TaskState>) => {
    roots.render(
      session({ ...task, ...patch }, false, undefined, undefined, undefined, {
        ordinaryDraftStore,
      }),
      root,
    );
  };
  const composer = () =>
    root.querySelector<HTMLTextAreaElement>(".input-box textarea");

  ordinaryDraftStore.prepend(task.uuid, "First recovery");
  display({});
  expect(composer()?.value).toBe("First recovery");
  const edited = "First recovery edited";
  await act(() => {
    const textarea = composer()!;
    textarea.value = edited;
    textarea.dispatchEvent(new Event("input", { bubbles: true }));
  });
  expect(ordinaryDraftStore.read(task.uuid)).toBe(edited);

  display({
    pendingAskUser: {
      toolUseId: "ask",
      questions: [
        {
          multiSelect: false,
          question: "Choose",
          header: "Choice",
          options: [],
        },
      ],
      draft: {
        answers: [{ selectedOptions: [], other: false, customText: "" }],
        comment: "",
      },
    },
  });
  expect(root.querySelector(".ask-question-header")?.textContent).toBe(
    "Choice",
  );
  expect(composer()).toBeNull();

  display({});
  expect(composer()?.value).toBe(edited);

  await act(() => {
    ordinaryDraftStore.prepend(task.uuid, "Second recovery");
  });
  expect(composer()?.value).toBe(`Second recovery\n\n${edited}`);
});

it.each([
  ["Recovered prompt \n", "Recovered prompt"],
  ["First\r\nsecond\rthird", "First\nsecond\nthird"],
])(
  "preserves a backward selection when prepending %j",
  async (recovered, prefix) => {
    const root = roots.create();
    const task = { ...makeTaskState(7), alive: true, historyLoaded: true };
    const ordinaryDraftStore = modelDraftStore();
    const display = () => {
      roots.render(
        session(task, false, undefined, undefined, undefined, {
          ordinaryDraftStore,
        }),
        root,
      );
    };

    display();
    const textarea = root.querySelector<HTMLTextAreaElement>(
      ".input-box textarea",
    )!;
    const draft = " \tMy selected draft";
    const selectedText = "selected";
    const start = draft.indexOf(selectedText);
    await act(() => {
      textarea.focus();
      textarea.value = draft;
      textarea.dispatchEvent(new Event("input", { bubbles: true }));
    });
    textarea.setSelectionRange(start, start + selectedText.length, "backward");

    await act(() => {
      ordinaryDraftStore.prepend(task.uuid, recovered);
    });

    expect(textarea.value).toBe(`${prefix}\n\nMy selected draft`);
    expect(document.activeElement).toBe(textarea);
    expect(
      textarea.value.slice(textarea.selectionStart, textarea.selectionEnd),
    ).toBe(selectedText);
    expect(textarea.selectionDirection).toBe("backward");
  },
);

it.each([
  { alive: true, refusal: "Backgrounding is unavailable", count: 0 },
  { alive: false, refusal: "The session is not running", count: 0 },
  { alive: true, refusal: null, count: 1 },
])(
  "shows $count Background controls with alive=$alive and refusal=$refusal",
  ({ alive, refusal, count }) => {
    let task = reduceMessage(
      {
        ...makeTaskState(7),
        alive,
        historyLoaded: true,
        actionRefusals: {
          ...testTaskActionRefusals,
          background_tool_call: refusal,
        },
      },
      {
        type: "session/init",
        session_id: "sid",
        model: "claude-sonnet",
        cwd: "/w",
        tools: [],
        agent_version: "1.0.0",
        permission_mode: "default",
        agent: "claude",
      },
    );
    task = reduceMessage(
      task,
      {
        type: "item/started",
        item_id: "bash-call",
        item_type: "tool_use",
        name: "Bash",
        input: { command: "echo hello" },
      },
      0,
      undefined,
      { rowBase: 0 },
    );
    task = reduceMessage(
      task,
      {
        type: "task/started",
        task_id: "bash-task",
        tool_use_id: "bash-call",
        is_backgrounded: false,
      },
      1,
      undefined,
      { base: 0 },
    );

    const root = document.createElement("div");
    root.innerHTML = renderToString(session(task, false, undefined, vi.fn()));

    expect(root.querySelectorAll(".btn-background")).toHaveLength(count);
  },
);

it("omits the creator label and chip when a session has no creator", () => {
  const root = document.createElement("div");
  root.innerHTML = renderToString(
    session({
      historyLoaded: true,
      messages: [{ id: "prompt", type: "user", content: [] }],
    }),
  );

  const messages = root.querySelector(".message-list")!;
  expect(messages.textContent).not.toContain("Created by");
  expect(
    messages.querySelector('[data-testid="banner-created-by"]'),
  ).toBeNull();
});

it("keeps raw inspection when history mutations are unavailable", () => {
  const state: Partial<TaskState> = {
    historyLoaded: true,
    messages: [
      { id: "prompt", type: "user", content: [], seq: 1, rawSource: {} },
    ],
    replacementEvents: new Map([
      [
        1,
        {
          type: "item/started",
          item_id: "prompt",
          item_type: "user_message",
          history_boundary: { anchor: "before:turn", kind: "user" },
        },
      ],
    ]),
    historyOperations: {
      fork: { first_user: "jsonl" },
      undo: { first_user: "jsonl" },
    },
  };
  const imported = renderToString(session({ ...state, status: "completed" }));
  for (const status of ["completed", "importable"] as const) {
    const readOnly = renderToString(
      session({
        ...state,
        status,
        actionRefusals: {
          ...testTaskActionRefusals,
          promote:
            status === "importable" ? null : testTaskActionRefusals.promote,
          fork: "Forking is unavailable",
          undo: "Undo is unavailable",
          edit_message: "Message editing is unavailable",
          edit_raw_event: "Raw event editing is unavailable",
          send: "Sending is unavailable",
        },
      }),
    );
    for (const action of ["fork-btn", "undo-btn", "Edit message"]) {
      expect(imported).toContain(action);
      expect(readOnly).not.toContain(action);
    }
    expect(readOnly).toContain("View source");
  }
});

it.each([false, true])(
  "disables Pause or Unpause until the row carries admission (paused: %s)",
  async (paused) => {
    const root = roots.create();
    const onSetPaused = vi.fn();
    const catalogTask = taskStateFromCatalogRow(
      { tid: 7, child_count: 0, status: "active", alive: true, paused },
      undefined,
      undefined,
      0,
    );
    const display = (task: TaskState) => {
      roots.render(
        session(task, false, undefined, undefined, undefined, { onSetPaused }),
        root,
      );
    };
    const pause = () =>
      root.querySelector<HTMLButtonElement>(".btn-banner-pause");

    display(catalogTask);
    expect(pause()?.disabled).toBe(true);

    display({ ...catalogTask, actionRefusals: testTaskActionRefusals });
    expect(pause()?.getAttribute("aria-pressed")).toBe(String(paused));
    await act(() => {
      pause()!.click();
    });
    expect(onSetPaused).toHaveBeenCalledExactlyOnceWith(7, !paused);
  },
);

it("waits for details before offering Kill in an ordinary session", () => {
  const root = roots.create();
  const catalogTask = taskStateFromCatalogRow(
    { tid: 7, child_count: 0, status: "active", alive: true, canKill: true },
    undefined,
    undefined,
    0,
  );
  const kill = () => root.querySelector<HTMLButtonElement>(".btn-banner-stop");

  roots.render(session(catalogTask), root);
  expect(kill()).toBeNull();

  roots.render(
    session(applyTaskDetails(catalogTask, { killScope: "Kill task process" })),
    root,
  );
  expect(kill()?.title).toBe("Kill task process");
});

it("hides the unavailable composer and keeps End disabled with its reason", () => {
  const root = document.createElement("div");
  const state = { historyLoaded: true, alive: true, canKill: true };
  root.innerHTML = renderToString(session(state));
  expect(root.querySelector("textarea")).not.toBeNull();
  expect(root.querySelector(".btn-banner-stop")).not.toBeNull();
  expect(root.querySelector(".btn-banner-end")).not.toBeNull();

  root.innerHTML = renderToString(
    session({
      ...state,
      canKill: false,
      actionRefusals: {
        ...testTaskActionRefusals,
        draft: "Draft editing is unavailable",
        send: "Sending is unavailable",
        stop: "Ending is unavailable",
      },
    }),
  );
  expect(root.querySelector("textarea")).toBeNull();
  expect(root.querySelector(".btn-banner-stop")).toBeNull();
  expect(root.querySelector(".btn-banner-end")).toMatchObject({
    disabled: true,
    title: "Ending is unavailable",
  });
});

it.each([
  ["an exported session", true, "/w/report.md", "/w/app.d"],
  ["a session with an empty cwd", false, "report.md", "app.d"],
] as const)(
  "renders assistant local embeds inert in %s",
  async (_name, exported, report, source) => {
    const previousObserver = globalThis.IntersectionObserver;
    vi.stubGlobal(
      "IntersectionObserver",
      class {
        constructor(
          private readonly callback: (
            entries: { isIntersecting: boolean }[],
          ) => void,
        ) {}

        observe() {
          this.callback([{ isIntersecting: true }]);
        }
        unobserve() {}
        disconnect() {}
      },
    );
    const fetchMock = vi
      .spyOn(globalThis, "fetch")
      .mockImplementation(() => new Promise(() => {}));
    const root = roots.create();

    try {
      await act(() => {
        roots.render(
          session(
            {
              historyLoaded: true,
              status: "completed",
              model: "claude-sonnet",
              sessionInfo: {
                sessionId: "sid",
                version: "1.0.0",
                cwd: exported ? "/w" : "",
                tools: [],
                permission_mode: "default",
              },
              messages: [
                {
                  id: "reply",
                  type: "assistant",
                  content: [],
                  blockIds: ["text"],
                },
              ],
              blocks: new Map([
                [
                  "text",
                  {
                    itemId: "text",
                    type: "text",
                    text: `![Local report](${report}) [Source](${source})`,
                    completed: true,
                    creationOrder: 0,
                  },
                ],
              ]),
            },
            exported,
          ),
          root,
        );
      });

      const markdown = root.querySelector(".assistant-message .markdown")!;
      expect(
        Array.from(
          markdown.querySelectorAll("span.local-file-link-inert"),
          (span) => span.textContent,
        ),
      ).toEqual(["Local report", "Source"]);
      expect(markdown.querySelector("a, img, button, figure")).toBeNull();
      expect(fetchMock).not.toHaveBeenCalled();
    } finally {
      fetchMock.mockRestore();
      vi.stubGlobal("IntersectionObserver", previousObserver);
    }
  },
);

describe("SessionView linked files", () => {
  const report = "/w/report.md";
  const notes = "/w/notes.md";

  function linkedSession() {
    const task = makeTaskState(7, false, false, undefined, true);
    task.status = "completed";
    task.effectiveCwd = "/w";
    task.messages = [
      { id: "reply", type: "assistant", content: [], blockIds: ["text"] },
    ];
    task.blocks = new Map();
    task.blocks.set("text", {
      itemId: "text",
      type: "text",
      text: `[Report](${report}) [Notes](${notes})`,
      completed: true,
      creationOrder: 0,
    });
    return task;
  }

  async function click(root: HTMLElement, selector: string) {
    await act(() => {
      const button = root.querySelector<HTMLButtonElement>(selector);
      expect(button).not.toBeNull();
      button!.click();
    });
  }

  function openLink(root: HTMLElement, path: string) {
    return click(root, `button[aria-label="Open ${path} in the file viewer"]`);
  }

  function selectedPath(root: HTMLElement) {
    return root
      .querySelector(".file-tree-item.selected")
      ?.getAttribute("title");
  }

  it("resolves relative links without session init metadata", () => {
    const task = linkedSession();
    task.blocks.get("text")!.text = "[Report](docs/report.md)";
    const root = roots.create();
    roots.render(session(task), root);

    expect(
      root
        .querySelector(".assistant-message .markdown a")
        ?.getAttribute("href"),
    ).toBe(`${serverEndpoints.liveFile}?tid=7&path=%2Fw%2Fdocs%2Freport.md`);
  });

  it("opens a link in Live and keeps its tree entry when reopened via another link", async () => {
    const root = roots.create();
    const task = linkedSession();
    roots.render(session(task), root);
    await openLink(root, report);
    expect(selectedPath(root)).toBe(report);
    expect(
      root.querySelector(".content-viewer-tabs .active")?.textContent,
    ).toBe("Live");

    await click(root, ".file-viewer-close");
    expect(root.querySelector(".file-viewer")).toBeNull();

    await openLink(root, notes);
    expect(selectedPath(root)).toBe(notes);
    expect(
      root.querySelectorAll(`.file-tree-item[title="${report}"]`),
    ).toHaveLength(1);
  });

  function linkedEditSession(cwd: string) {
    let task = reduceMessage(linkedSession(), {
      type: "session/init",
      model: "claude-sonnet",
      agent_version: "1.0.0",
      session_id: "sid",
      cwd,
      tools: [],
      permission_mode: "default",
      agent: "claude",
    });
    task = reduceMessage(
      task,
      {
        type: "item/started",
        item_type: "tool_use",
        item_id: "write-report",
        name: "Write",
        input: { file_path: "./docs/report.md", content: "# Report" },
      },
      0,
      undefined,
      { rowBase: 0 },
    );
    task = reduceMessage(
      task,
      {
        type: "item/result",
        item_id: "write-report",
        content: [],
      },
      1,
      undefined,
      { base: 0 },
    );
    return reduceMessage(
      task,
      {
        type: "item/started",
        item_type: "text",
        item_id: "link-report",
        text: "[Report](docs/report.md)",
      },
      2,
      undefined,
      { rowBase: 0 },
    );
  }

  it("opens a relative Markdown link in the same entry as a tracked edit", async () => {
    const root = roots.create();
    roots.render(session(linkedEditSession("/w")), root);

    const path = "/w/docs/report.md";
    await click(root, 'button[title="View file"]');
    expect(selectedPath(root)).toBe(path);
    await openLink(root, path);
    expect(selectedPath(root)).toBe(path);
    expect(root.querySelectorAll(".file-tree-item")).toHaveLength(1);
    expect(
      Array.from(
        root.querySelectorAll(".content-viewer-tabs button"),
        (tab) => tab.textContent,
      ),
    ).toEqual(["Source", "Diff", "Cumulative", "Rendered", "Live"]);
    expect(
      root.querySelector(".content-viewer-tabs .active")?.textContent,
    ).toBe("Live");
  });

  it("uses the session directory for tool paths and the task directory for Markdown", async () => {
    const root = roots.create();
    roots.render(session(linkedEditSession("/agent")), root);

    await click(root, 'button[title="View file"]');
    expect(selectedPath(root)).toBe("/agent/docs/report.md");

    await openLink(root, "/w/docs/report.md");
    expect(selectedPath(root)).toBe("/w/docs/report.md");
  });

  it("keeps edit-derived views available without Live in an exported session", async () => {
    const root = roots.create();
    const initial = { ...linkedSession(), configuredDriver: "claude" as const };
    let task = reduceMessage(
      initial,
      {
        type: "item/started",
        item_type: "tool_use",
        item_id: "write-export",
        name: "Write",
        input: { file_path: report, content: "# Exported edit" },
      },
      0,
      undefined,
      { rowBase: 0 },
    );
    task = reduceMessage(
      task,
      {
        type: "item/result",
        item_id: "write-export",
        content: [],
      },
      1,
      undefined,
      { base: 0 },
    );

    const fetchMock = vi.spyOn(globalThis, "fetch");
    try {
      roots.render(session(task, true), root);
      await click(root, 'button[title="View file"]');
      expect(selectedPath(root)).toBe(report);
      expect(
        Array.from(
          root.querySelectorAll(".content-viewer-tabs button"),
          (tab) => tab.textContent,
        ),
      ).toEqual(["Source", "Diff", "Cumulative", "Rendered"]);
      expect(root.querySelector(".edit-history")).not.toBeNull();
      expect(fetchMock).not.toHaveBeenCalled();
    } finally {
      fetchMock.mockRestore();
    }
  });

  it("shows the current view when undo removes the selected edit", async () => {
    const root = roots.create();
    const task = linkedSession();
    const first = {
      toolUseId: "first",
      messageId: "reply",
      filePath: report,
      type: "write",
      op: "add",
      status: "applied",
      payload: { mode: "full_content", content: "# First edit" },
    } as const;
    const second = {
      ...first,
      toolUseId: "second",
      op: "update",
      payload: { mode: "full_content", content: "# Second edit" },
    } as const;
    task.trackedFiles = new Map([
      [report, { path: report, edits: [first, second] }],
    ]);
    roots.render(session(task), root);
    await openLink(root, report);
    // Opening the linked file selects its latest edit.
    expect(
      root.querySelector(".edit-history-item.selected")?.textContent,
    ).toContain("#2");

    const trackedFiles = new Map([[report, { path: report, edits: [first] }]]);
    roots.render(session({ ...task, trackedFiles }), root);

    expect(selectedPath(root)).toBe(report);
    expect(root.querySelector(".edit-history-item.selected")).toBeNull();
    expect(root.querySelector(".edit-history-item")?.textContent).toContain(
      "#1",
    );
    expect(
      root.querySelector(".content-viewer-tabs .active")?.textContent,
    ).toBe("Live");
  });

  it("restores the selected edit after replay empties and rebuilds tracked history", async () => {
    const root = roots.create();
    const task = linkedSession();
    task.trackedFiles = new Map();
    task.trackedFiles.set(report, {
      path: report,
      edits: [
        {
          toolUseId: "write",
          messageId: "reply",
          filePath: report,
          type: "write",
          op: "add",
          status: "applied",
          source: "claude-tool",
          payload: { mode: "full_content", content: "# Original edit" },
        },
      ],
    });
    roots.render(session(task), root);
    await openLink(root, report);
    expect(selectedPath(root)).toBe(report);

    expect(
      root.querySelector(".edit-history-item.selected")?.textContent,
    ).toContain("#1");
    roots.render(session(resetTaskForHistoryReplay(task, 1)), root);
    expect(root.querySelector(".edit-history-item.selected")).toBeNull();
    expect(selectedPath(root)).toBe(report);
    expect(
      root.querySelector(".content-viewer-tabs .active")?.textContent,
    ).toBe("Live");

    const original = task.trackedFiles.get(report)!.edits[0]!;
    roots.render(
      session({
        ...task,
        trackedFiles: new Map([
          [report, { path: report, edits: [{ ...original }] }],
        ]),
      }),
      root,
    );
    expect(
      root.querySelector(".edit-history-item.selected")?.textContent,
    ).toContain("#1");

    const earlier = { ...original, toolUseId: "earlier" };
    roots.render(
      session({
        ...task,
        trackedFiles: new Map([
          [report, { path: report, edits: [earlier, { ...original }] }],
        ]),
      }),
      root,
    );
    expect(
      root.querySelector(".edit-history-item.selected")?.textContent,
    ).toContain("#2");
  });
});

describe("tracked files", () => {
  it("opens and closes the tracked-files viewer from the task bar", async () => {
    const root = roots.create();
    const paths = [
      "/project/z.txt",
      "/project/dir/b.txt",
      "/project/dir/a.txt",
    ];
    const trackedFiles: TaskState["trackedFiles"] = new Map(
      paths.map((path) => [
        path,
        {
          path,
          edits: [
            {
              toolUseId: path,
              messageId: "write",
              filePath: path,
              type: "write",
              op: "add",
              status: "applied",
              payload: { mode: "full_content", content: "tracked text" },
            },
          ],
        },
      ]),
    );
    roots.render(session({ trackedFiles }), root);

    const files = root.querySelector<HTMLButtonElement>(
      '[aria-label="Files 3"]',
    )!;
    expect(root.querySelector(".file-viewer")).toBeNull();
    await act(() => {
      files.click();
    });
    expect(files.getAttribute("aria-pressed")).toBe("true");
    expect(
      root.querySelector(".file-tree-item.selected")?.getAttribute("title"),
    ).toBe("/project/dir/a.txt");
    expect(
      root.querySelector(".content-viewer-tabs button.active")?.textContent,
    ).toBe("Cumulative");
    const file = trackedFiles.get("/project/dir/a.txt")!;
    const updatedFiles = new Map(trackedFiles);
    updatedFiles.set(file.path, {
      ...file,
      edits: [
        ...file.edits,
        {
          ...file.edits[0]!,
          toolUseId: "later-write",
          op: "update",
          payload: { mode: "full_content", content: "newly tracked text" },
        },
      ],
    });
    expect(root.querySelector(".content-viewer-body")?.textContent).toContain(
      "tracked text",
    );
    roots.render(session({ trackedFiles: updatedFiles }), root);
    expect(root.querySelector(".content-viewer-body")?.textContent).toContain(
      "newly tracked text",
    );

    await act(() => {
      files.click();
    });
    expect(files.getAttribute("aria-pressed")).toBe("false");
    expect(root.querySelector(".file-viewer")).toBeNull();
  });
});

it.each([
  {
    prompt: {
      pendingPermission: {
        allowForSession: false,
        denyReason: true,
        draft: { reasonOpen: false, reason: "" },
        toolUseId: "permission",
        toolName: "Bash",
        input: { command: "ls" },
      },
    },
    toast: "Click Deny to add a reason, then quote into it",
  },
])(
  "preserves the selection and shows '$toast' on quote shortcut",
  async ({ prompt, toast }) => {
    const root = roots.create();
    const addToast = vi.fn();
    const selectedText = "Text to quote";
    roots.render(
      session(
        {
          ...prompt,
          historyLoaded: true,
          messages: [
            {
              id: "prompt",
              type: "user",
              content: [{ type: "text", text: selectedText }],
            },
          ],
        },
        false,
        addToast,
      ),
      root,
    );

    const range = document.createRange();
    range.selectNodeContents(
      root.querySelector(".message-list .user-message")!,
    );
    const selection = window.getSelection()!;
    try {
      await act(() => {
        selection.removeAllRanges();
        selection.addRange(range);
      });
      expect(selection.toString()).toContain(selectedText);
      const before = selection.toString();
      const shortcut = new KeyboardEvent("keydown", {
        key: "r",
        bubbles: true,
        cancelable: true,
      });
      await act(() => {
        document.dispatchEvent(shortcut);
      });
      expect(addToast).toHaveBeenCalledExactlyOnceWith("info", toast);
      expect(selection.toString()).toBe(before);
      expect(shortcut.defaultPrevented).toBe(true);
    } finally {
      selection.removeAllRanges();
    }
  },
);

describe("SessionView Markdown copy shortcut", () => {
  const selection = window.getSelection()!;
  const markdown = "**Selected text**";
  const clipboard = { setData: vi.fn() };
  function dispatchCopy() {
    const event = new Event("copy", { bubbles: true, cancelable: true });
    Object.defineProperty(event, "clipboardData", { value: clipboard });
    return document.dispatchEvent(event);
  }

  const execCommand = vi.fn((command: string) => {
    expect(command).toBe("copy");
    expect(dispatchCopy()).toBe(false);
    return true;
  });

  beforeEach(() => {
    clipboard.setData.mockClear();
    execCommand.mockClear();
    Object.defineProperty(document, "execCommand", {
      configurable: true,
      value: execCommand,
    });
  });

  afterEach(() => {
    selection.removeAllRanges();
    Reflect.deleteProperty(document, "execCommand");
  });

  function renderMessage(messageMarkdown = markdown) {
    const root = roots.create();
    const addToast = vi.fn();
    roots.render(
      session(
        {
          historyLoaded: true,
          messages: [
            { id: "reply", type: "assistant", content: [], blockIds: ["text"] },
          ],
          blocks: new Map([
            [
              "text",
              {
                itemId: "text",
                type: "text",
                text: messageMarkdown,
                completed: true,
                creationOrder: 0,
              },
            ],
          ]),
        },
        false,
        addToast,
      ),
      root,
    );

    const text = root.querySelector(".message-list strong")!.firstChild as Text;
    selection.setBaseAndExtent(text, 0, text, text.length);
    return { root, text, addToast };
  }

  function press(target: EventTarget, options: KeyboardEventInit = {}) {
    const event = new KeyboardEvent("keydown", {
      key: "c",
      bubbles: true,
      cancelable: true,
      ...options,
    });
    target.dispatchEvent(event);
    return event;
  }

  function selectCollapsedRanges(text: Text) {
    const multi = mockMultiRangeSelection();
    multi.selection.removeAllRanges();
    for (const offset of [0, text.length]) {
      const range = document.createRange();
      range.setStart(text, offset);
      range.collapse(true);
      multi.selection.addRange(range);
    }
    expect(multi.selection.isCollapsed).toBe(false);
    return multi;
  }

  it("copies the Markdown as plain text and leaves the message selected", () => {
    const { text, addToast } = renderMessage();

    expect(press(document).defaultPrevented).toBe(true);
    expect(clipboard.setData).toHaveBeenCalledExactlyOnceWith(
      "text/plain",
      markdown,
    );
    expect(addToast).toHaveBeenCalledExactlyOnceWith(
      "info",
      "Copied as Markdown",
    );
    expect(selection.anchorNode).toBe(text);
    expect(selection.anchorOffset).toBe(0);
    expect(selection.focusNode).toBe(text);
    expect(selection.focusOffset).toBe(text.length);
  });

  it.each([
    ["Control", { ctrlKey: true }],
    ["Meta", { metaKey: true }],
    ["Alt", { altKey: true }],
    ["Shift", { shiftKey: true }],
  ] as const)("leaves %s-modified copy alone", (_modifier, options) => {
    const { addToast } = renderMessage();

    expect(press(document, options).defaultPrevented).toBe(false);
    expect(execCommand).not.toHaveBeenCalled();
    expect(addToast).not.toHaveBeenCalled();
  });

  it("leaves typing in the composer alone while a message is selected", () => {
    const { root, addToast } = renderMessage();

    expect(press(root.querySelector("textarea")!).defaultPrevented).toBe(false);
    expect(execCommand).not.toHaveBeenCalled();
    expect(addToast).not.toHaveBeenCalled();
  });

  it.each(["collapsed", "outside"] as const)(
    "focuses the composer for c with a selection that is %s",
    (kind) => {
      const { root, text, addToast } = renderMessage();
      if (kind === "collapsed") {
        selection.collapse(text, 0);
      } else {
        const outside = roots.create();
        outside.textContent = "Outside the session";
        selection.selectAllChildren(outside);
      }

      expect(press(document).defaultPrevented).toBe(false);
      expect(execCommand).not.toHaveBeenCalled();
      expect(addToast).not.toHaveBeenCalled();
      expect(document.activeElement).toBe(root.querySelector("textarea"));
    },
  );

  it.each([false, true])(
    "focuses the composer when execCommand returns %s without a copy event",
    (commandResult) => {
      const { root, addToast } = renderMessage();
      execCommand.mockReturnValueOnce(commandResult);

      expect(press(document).defaultPrevented).toBe(false);
      expect(execCommand).toHaveBeenCalledExactlyOnceWith("copy");
      expect(addToast).not.toHaveBeenCalled();
      expect(document.activeElement).toBe(root.querySelector("textarea"));

      expect(dispatchCopy()).toBe(true);
      expect(clipboard.setData).not.toHaveBeenCalled();
    },
  );

  it("focuses the composer for c when every message range is collapsed", () => {
    const { root, text, addToast } = renderMessage();
    const multi = selectCollapsedRanges(text);
    try {
      expect(press(document).defaultPrevented).toBe(false);
      expect(document.activeElement).toBe(root.querySelector("textarea"));
      expect(execCommand).not.toHaveBeenCalled();
      expect(addToast).not.toHaveBeenCalled();
    } finally {
      multi.restore();
    }
  });

  it("does not quote or clear collapsed message ranges on r", () => {
    const { root, text } = renderMessage();
    const multi = selectCollapsedRanges(text);
    try {
      expect(press(document, { key: "r" }).defaultPrevented).toBe(false);
      expect(root.querySelector("textarea")!.value).toBe("");
      expect(multi.selection.rangeCount).toBe(2);
    } finally {
      multi.restore();
    }
  });

  it("focuses the composer when the copy listener writes but execCommand returns false", () => {
    const { root, addToast } = renderMessage();
    execCommand.mockImplementationOnce(() => {
      expect(dispatchCopy()).toBe(false);
      return false;
    });

    expect(press(document).defaultPrevented).toBe(false);
    expect(document.activeElement).toBe(root.querySelector("textarea"));
    expect(clipboard.setData).toHaveBeenCalledExactlyOnceWith(
      "text/plain",
      markdown,
    );
    expect(addToast).not.toHaveBeenCalled();
  });

  it("copies all selected ranges as Markdown in document order", () => {
    const laterMarkdown = "*Later text*";
    const { root } = renderMessage(
      `${markdown}\n\nUnselected\n\n${laterMarkdown}`,
    );
    const [first, , last] = root.querySelectorAll(".message-list p");
    const earlier = document.createRange();
    earlier.selectNodeContents(first!);
    const later = document.createRange();
    later.selectNodeContents(last!);

    const multi = mockMultiRangeSelection();
    try {
      multi.selection.removeAllRanges();
      multi.selection.addRange(later);
      multi.selection.addRange(earlier);

      expect(press(document).defaultPrevented).toBe(true);
      expect(clipboard.setData).toHaveBeenCalledExactlyOnceWith(
        "text/plain",
        `${markdown}\n\n${laterMarkdown}`,
      );
    } finally {
      multi.restore();
    }
  });

  it("keeps the mobile Quote button after copying and hides it after quoting", async () => {
    const previousMatchMedia = window.matchMedia;
    vi.stubGlobal("matchMedia", (query: string) => ({
      addEventListener() {},
      removeEventListener() {},
      matches: query === "(pointer: coarse)",
    }));
    Object.defineProperty(Range.prototype, "getBoundingClientRect", {
      configurable: true,
      value: () => new DOMRect(10, 20, 30, 40),
    });
    const selectionChanged = () => {
      document.dispatchEvent(new Event("selectionchange"));
    };

    try {
      const { root, text } = renderMessage();
      const quoteButton = () =>
        root.querySelector<HTMLButtonElement>(".quote-selection-btn");

      await act(selectionChanged);
      expect(quoteButton()?.textContent).toBe("Quote");

      await act(() => {
        press(document);
        selectionChanged();
      });
      expect(clipboard.setData).toHaveBeenCalledExactlyOnceWith(
        "text/plain",
        markdown,
      );
      expect(quoteButton()?.textContent).toBe("Quote");

      await act(() => {
        quoteButton()!.click();
        selectionChanged();
      });
      expect(quoteButton()).toBeNull();
      expect(selection.rangeCount).toBe(0);
      expect(root.querySelector("textarea")!.value).toBe(`> ${markdown}\n\n`);

      const multi = selectCollapsedRanges(text);
      try {
        await act(selectionChanged);
        expect(quoteButton()).toBeNull();
      } finally {
        multi.restore();
      }
    } finally {
      Reflect.deleteProperty(Range.prototype, "getBoundingClientRect");
      vi.stubGlobal("matchMedia", previousMatchMedia);
    }
  });
});

describe("existing task details", () => {
  it.each([undefined, 12])(
    "shows the creator only in the task details panel when supplied (%j)",
    async (createdByTid) => {
      const root = roots.create();
      roots.render(
        session(
          {
            historyLoaded: true,
            messages: [{ id: "prompt", type: "user", content: [] }],
          },
          false,
          undefined,
          undefined,
          createdByTid,
        ),
        root,
      );
      expect(root.querySelector('a[href="/task/12"]')).toBeNull();

      const toggle = root.querySelector<HTMLButtonElement>(
        'button[aria-label="Task details"]',
      )!;
      await act(() => {
        toggle.click();
      });
      const panel = root.querySelector('section[aria-label="Task details"]')!;
      expect(panel).not.toBeNull();
      expect(root.querySelector(".message-list")?.textContent).not.toContain(
        "Created by",
      );
      expect(panel.querySelector('[aria-label="Task settings"]')).toBeNull();
      if (createdByTid !== undefined) {
        expect(
          panel.querySelector('a[href="/task/12"]')?.textContent,
        ).toContain("Task #12");
      } else {
        expect(panel.textContent).not.toContain("Created by");
      }
    },
  );

  const settingsAgent = agentInfoEntry({
    availability: "available" as const,
    name: "claude",
    supports_steering: true,
    driver: "claude",
    supports_effort: true,
  });
  const defaults = {
    model_class: "large",
    model: "inherited-model",
    effort: "medium",
    supports_effort: true,
    read_only: false,
    allow_native_subagents: false,
    status_file: false,
    native_subagents_permitted: false,
    unsandboxed_command_execution: "ask",
    isolate_filesystem: true,
    isolate_processes: true,
    isolate_environment: true,
    allow_privileged_overrides: false,
    prompt_template: "",
    system_prompt_template: null,
  };
  const settings = {
    defaults: { agentName: settingsAgent.name, taskType: "", values: defaults },
    edit: existingTaskSettings({ effort: "high" }, "claude", ""),
  };

  function clickDetails(root: HTMLElement) {
    return act(() => {
      root.querySelector<HTMLButtonElement>(".task-bar-panel-toggle")!.click();
    });
  }

  it("shows allowed same-driver options and disables the picker with one choice", async () => {
    const root = roots.create();
    const onExistingAgentChange = vi.fn();
    const otherDriver = agentInfoEntry({
      name: "codex",
      driver: "codex",
      supports_steering: true,
      availability: "available" as const,
    });
    const peer = agentInfoEntry({
      name: "work",
      supports_steering: true,
      driver: "claude",
      display_name: "Claude Code",
      availability: "not_installed" as const,
    });
    const render = (
      alive: boolean,
      settingsAllowedAgents?: string[],
      rosterReady = true,
      settingsRetainedAgents?: string[],
    ) => {
      roots.render(
        session(
          {
            status: "completed",
            agentName: "claude",
            configuredDriver: "claude",
            alive,
            agentBound: true,
            firstSubmissionAccepted: true,
          },
          false,
          undefined,
          undefined,
          undefined,
          {
            settingsAgent: rosterReady ? settingsAgent : undefined,
            settingsAgents: rosterReady
              ? [settingsAgent, peer, otherDriver]
              : undefined,
            settingsAllowedAgents,
            settingsRetainedAgents,
            settings,
            requestTaskSettings: vi.fn(),
            onExistingOverridesChange: vi.fn(),
            onExistingAgentChange,
          },
        ),
        root,
      );
    };
    const picker = () =>
      root.querySelector<HTMLSelectElement>(
        ".task-settings-field select[id$='-agent']",
      );
    const infoAgent = () =>
      [...root.querySelectorAll(".task-panel-info dt")].find(
        (label) => label.textContent === "Agent",
      );
    render(false);
    await clickDetails(root);
    expect(picker()).toMatchObject({ disabled: true, value: "claude" });
    expect([...picker()!.options].map(({ value }) => value)).toEqual([
      "claude",
    ]);

    render(false, ["claude", "work", "codex"], false);
    expect(root.querySelector("label .text-input")).toMatchObject({
      disabled: true,
      value: "claude",
    });

    render(false, ["claude", "work", "codex"]);
    expect([...picker()!.options].map(({ value }) => value)).toEqual([
      "claude",
      "work",
    ]);
    const peerOption = picker()!.options.item(1)!;
    expect(peerOption.textContent).toBe("Claude Code (work) (not installed)");
    expect(peerOption.disabled).toBe(true);
    expect(picker()!.disabled).toBe(false);
    expect(infoAgent()).toBeUndefined();

    render(false, ["work"], true, ["claude"]);
    expect(
      [...picker()!.options].map(({ value, textContent, disabled }) => ({
        value,
        textContent,
        disabled,
      })),
    ).toEqual([
      { value: "claude", textContent: "claude", disabled: true },
      {
        value: "work",
        textContent: "Claude Code (work) (not installed)",
        disabled: true,
      },
    ]);

    render(true, ["claude", "work", "codex"]);
    expect(picker()!.disabled).toBe(true);
    expect(
      document
        .getElementById(picker()!.getAttribute("aria-describedby")!)
        ?.textContent.trim(),
    ).toBe("End the task to change");

    render(false, ["claude", "codex"]);
    expect([...picker()!.options].map(({ value }) => value)).toEqual([
      "claude",
    ]);
    expect(picker()!.disabled).toBe(true);
    expect(infoAgent()).toBeUndefined();
  });

  it.each(["visible", "hidden pool", "hidden unavailable"] as const)(
    "keeps hidden entries out of task settings choices (current agent: %s)",
    (kind) => {
      const currentHidden = kind !== "visible";
      const pool = kind === "hidden pool";
      const unavailable = kind === "hidden unavailable";
      const reason = "claude was not found";
      const label = pool
        ? "Current Claude — pool of 2"
        : "Current Claude (claude)" + (unavailable ? " (not installed)" : "");
      const root = roots.create();
      const current: typeof settingsAgent = {
        ...settingsAgent,
        hidden: currentHidden,
        driver: pool ? "" : settingsAgent.driver,
        pool_members: pool ? ["visible", "private"] : [],
        availability: unavailable ? "not_installed" : "available",
        unavailable_reason: unavailable ? reason : undefined,
        display_name: "Current Claude",
      };
      const visible = { ...settingsAgent, name: "visible" };
      const hidden = { ...settingsAgent, name: "private", hidden: true };
      roots.render(
        session(
          {
            status: pool ? "pending" : "completed",
            agentName: current.name,
            configuredDriver: pool ? undefined : "claude",
            agentBound: !pool,
            firstSubmissionAccepted: !pool,
          },
          false,
          undefined,
          undefined,
          undefined,
          {
            initiallyOpenSettings: true,
            settingsAgent: current,
            settingsAgents: [current, visible, hidden],
            settingsAllowedAgents: [current.name, visible.name, hidden.name],
            settings,
            requestTaskSettings: vi.fn(),
            onExistingAgentChange: vi.fn(),
            onExistingOverridesChange: vi.fn(),
          },
        ),
        root,
      );

      const picker = root.querySelector<HTMLSelectElement>(
        ".task-settings-field select",
      )!;
      expect([...picker.options].map(({ value }) => value)).toEqual([
        current.name,
        visible.name,
      ]);
      expect(picker.disabled).toBe(false);
      expect(picker.selectedOptions[0]).toMatchObject({
        value: current.name,
        textContent: label,
        disabled: currentHidden,
      });
      expect(picker.options[1]?.disabled).toBe(false);
      if (pool) {
        expect(picker.title).toBe(label);
        expect(picker.selectedOptions[0]?.title).toBe(label);
        expect(
          root.querySelector(".agent-picker-pool-status")?.textContent,
        ).toBe("Pool of 2 · assigned at first message");
      }
      if (unavailable) {
        expect(picker.selectedOptions[0]?.title).toBe(reason);
        expect(
          root.querySelector(".agent-picker-unavailable-reason")?.textContent,
        ).toBe(reason);
      }
    },
  );

  it.each([
    { hidden: true, alternative: false, disabled: true },
    { hidden: true, alternative: true, disabled: false },
    { hidden: false, alternative: false, disabled: false },
  ])(
    "renders the fallback agent picker (hidden current: $hidden, alternative: $alternative)",
    ({ hidden, alternative, disabled }) => {
      const root = roots.create();
      const current = { ...settingsAgent, hidden };
      const catalog = alternative
        ? [current, { ...settingsAgent, name: "visible" }]
        : [current];
      const names = catalog.map(({ name }) => name);
      roots.render(
        session(
          {
            status: "completed",
            agentName: current.name,
            configuredDriver: "claude",
            agentBound: true,
            firstSubmissionAccepted: true,
          },
          false,
          undefined,
          undefined,
          undefined,
          {
            initiallyOpenSettings: true,
            settingsAgent: current,
            settingsAgents: catalog,
            settingsAllowedAgents: names,
            requestTaskSettings: vi.fn(),
            onExistingAgentChange: vi.fn(),
            onExistingOverridesChange: vi.fn(),
          },
        ),
        root,
      );

      const picker = root.querySelector<HTMLSelectElement>(
        ".task-settings-field select",
      )!;
      expect([...picker.options].map(({ value }) => value)).toEqual(names);
      expect(picker.selectedOptions[0]).toMatchObject({
        value: current.name,
        disabled: hidden,
      });
      expect(picker.disabled).toBe(disabled);
    },
  );

  it.each([
    { cached: false, allowed: true, retained: false, suffix: "" },
    { cached: true, allowed: true, retained: false, suffix: "" },
    { cached: true, allowed: false, retained: true, suffix: "" },
    { cached: true, allowed: false, retained: false, suffix: " (not allowed)" },
  ])(
    "preserves a bound agent name reused for a pool (cached: $cached, allowed: $allowed, retained: $retained)",
    async ({ cached, allowed, retained, suffix }) => {
      const root = roots.create();
      const pool = agentInfoEntry({
        name: "review",
        supports_steering: true,
        driver: "claude",
        availability: "available" as const,
        display_name: "Review team",
        pool_members: ["claude", "work"],
      });
      const replacement = agentInfoEntry({
        name: "work",
        driver: "claude",
        supports_steering: true,
        availability: "available" as const,
      });
      const onExistingAgentChange = vi.fn();
      roots.render(
        session(
          {
            status: "completed",
            agentName: pool.name,
            configuredDriver: "claude",
            agentBound: true,
            firstSubmissionAccepted: true,
          },
          false,
          undefined,
          undefined,
          undefined,
          {
            initiallyOpenSettings: true,
            settingsAgent: pool,
            settingsAgents: [pool, replacement],
            settingsAllowedAgents: allowed
              ? [pool.name, replacement.name]
              : [replacement.name],
            settingsRetainedAgents: retained ? [pool.name] : [],
            requestTaskSettings: vi.fn(),
            onExistingAgentChange,
            onExistingOverridesChange: vi.fn(),
            ...(cached && {
              settings: {
                defaults: { ...settings.defaults, agentName: pool.name },
                edit: existingTaskSettings({}, pool.name, ""),
              },
            }),
          },
        ),
        root,
      );

      const picker = root.querySelector<HTMLSelectElement>(
        ".task-settings-field select",
      );
      expect(picker).toMatchObject({ value: pool.name, disabled: false });
      expect(root.querySelector(".agent-picker-pool-status")).toBeNull();
      expect(picker!.title).toBe("");
      expect(picker!.selectedOptions[0]?.title).toBe("");
      const label = cached ? "Review team (review)" : "Review team";
      expect(
        [...picker!.options].map(({ value, textContent, disabled }) => ({
          value,
          textContent,
          disabled,
        })),
      ).toEqual([
        {
          value: pool.name,
          textContent: `${label} — pool of 2${suffix}`,
          disabled: true,
        },
        {
          value: replacement.name,
          textContent: replacement.name,
          disabled: false,
        },
      ]);
      await act(() => {
        picker!.value = replacement.name;
        picker!.dispatchEvent(new Event("change", { bubbles: true }));
      });
      expect(onExistingAgentChange).toHaveBeenCalledExactlyOnceWith(
        7,
        replacement.name,
      );
    },
  );

  it("offers concrete replacements for a failed task on an unallocated pool without requesting settings", async () => {
    const root = roots.create();
    const pool = agentInfoEntry({
      name: "rotation",
      driver: "",
      availability: "available",
      pool_members: ["claude", "work"],
    });
    const replacement = agentInfoEntry({
      name: "replacement",
      driver: "codex",
      availability: "available",
    });
    const requestTaskSettings = vi.fn();
    const onExistingAgentChange = vi.fn();
    roots.render(
      session(
        {
          status: "failed",
          agentName: pool.name,
          firstSubmissionAccepted: true,
        },
        false,
        undefined,
        undefined,
        undefined,
        {
          initiallyOpenSettings: true,
          requestTaskSettings,
          settingsAgent: pool,
          settingsAgents: [pool, replacement],
          settingsAllowedAgents: [pool.name, replacement.name],
          settings: { edit: existingTaskSettings({}, pool.name, "") },
          onExistingAgentChange,
          onExistingOverridesChange: vi.fn(),
        },
      ),
      root,
    );

    const picker = root.querySelector<HTMLSelectElement>(
      ".task-settings-field select",
    )!;
    expect(picker).toMatchObject({ value: pool.name, disabled: false });
    expect(
      [...picker.options].map(({ value, disabled }) => [value, disabled]),
    ).toEqual([
      [pool.name, true],
      [replacement.name, false],
    ]);
    await act(() => {
      picker.value = replacement.name;
      picker.dispatchEvent(new Event("change", { bubbles: true }));
    });
    expect(onExistingAgentChange).toHaveBeenCalledExactlyOnceWith(
      7,
      replacement.name,
    );
    expect(requestTaskSettings).not.toHaveBeenCalled();
  });

  it.each([false, true])(
    "restores a removed unbound pool after its replacement is refused (accepted: %s)",
    async (firstSubmissionAccepted) => {
      const root = roots.create();
      const removedPool = "removed-pool";
      const replacement = agentInfoEntry({
        name: "replacement",
        driver: "codex",
        supports_steering: true,
        availability: "available" as const,
      });
      const writeId = "agent-write";
      const requestTaskSettings = vi.fn();
      let edit = existingTaskSettings({}, removedPool, "");
      const onExistingAgentChange = vi.fn((_tid: number, name: string) => {
        edit = changeAgent(edit, name, writeId).state;
        render();
      });
      const render = () => {
        roots.render(
          session(
            {
              status: "failed",
              agentName: removedPool,
              firstSubmissionAccepted,
            },
            false,
            undefined,
            undefined,
            undefined,
            {
              initiallyOpenSettings: true,
              requestTaskSettings,
              settingsAgents: [replacement],
              settingsAllowedAgents: [replacement.name],
              onExistingAgentChange,
              settings: { edit },
            },
          ),
          root,
        );
      };
      render();
      const picker = root.querySelector<HTMLSelectElement>(
        ".task-settings-field select",
      )!;
      const expectSavedOption = () => {
        const savedOptions = [...picker.options].filter(
          ({ value }) => value === removedPool,
        );
        expect(savedOptions).toHaveLength(1);
        expect(savedOptions[0]).toMatchObject({
          disabled: true,
          textContent: removedPool,
        });
      };
      expect(picker).toMatchObject({ value: removedPool, disabled: false });
      expectSavedOption();
      await act(() => {
        picker.value = replacement.name;
        picker.dispatchEvent(new Event("change", { bubbles: true }));
      });
      expect(onExistingAgentChange).toHaveBeenCalledExactlyOnceWith(
        7,
        replacement.name,
      );
      expect(picker).toMatchObject({ value: replacement.name, disabled: true });

      expect(
        [...picker.options].filter(({ value }) => value === replacement.name),
      ).toHaveLength(1);
      expectSavedOption();

      const error = "Replacement agent refused";
      edit = settleAgent(edit, writeId, error);
      render();
      expect(picker).toMatchObject({ value: removedPool, disabled: false });
      expectSavedOption();
      expect(
        root.querySelector(".task-settings-error[role=alert]")?.textContent,
      ).toBe(`Change rejected. ${error} Previous value restored.`);
    },
  );

  it.each(["accepted", "rejected", "switched back"] as const)(
    "locks overrides while the optimistic agent change is pending, then %s",
    async (result) => {
      const root = roots.create();
      const peer = { ...settingsAgent, name: "work" };
      const requestTaskSettings = vi.fn();
      let pending = settings.edit;
      const onExistingAgentChange = vi.fn((tid: number, name: string) => {
        expect(tid).toBe(7);
        pending = changeAgent(pending, name, name).state;
        render(settingsAgent, pending, settings.defaults);
      });
      const render = (
        agent: typeof settingsAgent | typeof peer,
        edit: typeof settings.edit,
        cachedDefaults?: NonNullable<
          ComponentProps<typeof SessionView>["settings"]
        >["defaults"],
      ) => {
        roots.render(
          session(
            {
              status: "completed",
              agentName: agent.name,
              configuredDriver: "claude",
            },
            false,
            undefined,
            undefined,
            undefined,
            {
              settingsAgents: [settingsAgent, peer],
              settingsAllowedAgents: ["claude", "work"],
              requestTaskSettings,
              onExistingAgentChange,
              onExistingOverridesChange: vi.fn(),
              settingsAgent: agent,
              settings: { ...settings, edit, defaults: cachedDefaults },
            },
          ),
          root,
        );
      };
      const select = (field: string) =>
        root.querySelector<HTMLSelectElement>(`select[id$="-${field}"]`)!;
      render(settingsAgent, settings.edit, settings.defaults);
      await clickDetails(root);
      const picker = select("agent");
      const model = select("model_class");
      picker.focus();
      expect(document.activeElement).toBe(picker);
      expect(model.selectedOptions[0]?.text).toContain("inherited-model");

      const selectAgent = (name: string) =>
        act(() => {
          picker.value = name;
          picker.dispatchEvent(new Event("change", { bubbles: true }));
        });
      await selectAgent(peer.name);
      expect(onExistingAgentChange).toHaveBeenCalledExactlyOnceWith(
        7,
        peer.name,
      );
      const expectLoading = (
        selected = peer.name,
        message = `Switching to ${selected}…`,
      ) => {
        expect(select("agent")).toBe(picker);
        expect(picker.value).toBe(selected);
        expect(document.activeElement).toBe(picker);
        expect(select("model_class")).toBe(model);
        expect(model.selectedOptions[0]?.text).toBe("Default");
        expect(
          picker.parentElement?.querySelector('[role="status"]')?.textContent,
        ).toBe(message);
        expect([
          ...root.querySelectorAll(
            ".task-settings-form :is(button, input, select, textarea):enabled",
          ),
        ]).toEqual([picker]);
        expect(
          root.querySelector(".task-panel-info")?.textContent,
        ).not.toContain("Agent");
      };
      expectLoading();

      if (result === "accepted") {
        const accepted = settleAgent(
          observeAgent(pending, peer.name),
          peer.name,
        );
        render(peer, accepted);
        expectLoading(peer.name, "Loading work's settings…");
        render(peer, accepted, {
          agentName: peer.name,
          taskType: "",
          values: { ...defaults, model: "work-model" },
        });
        expect(picker.value).toBe(peer.name);
        expect(model.selectedOptions[0]?.text).toContain("work-model");
      } else if (result === "rejected") {
        const rejected = settleAgent(
          pending,
          peer.name,
          "Different history root",
        );
        render(settingsAgent, rejected, settings.defaults);
        expect(requestTaskSettings).toHaveBeenCalledExactlyOnceWith(7);
        expect(picker.value).toBe(settingsAgent.name);
        expect(model.selectedOptions[0]?.text).toContain("inherited-model");
      } else {
        await selectAgent(settingsAgent.name);
        expectLoading(settingsAgent.name);

        const firstAccepted = settleAgent(
          observeAgent(pending, peer.name),
          peer.name,
        );
        render(peer, firstAccepted);
        expectLoading(settingsAgent.name);

        const backObserved = observeAgent(firstAccepted, settingsAgent.name);
        render(settingsAgent, backObserved, settings.defaults);
        expectLoading(settingsAgent.name);

        const backAccepted = settleAgent(backObserved, settingsAgent.name);
        render(settingsAgent, backAccepted);
        expectLoading(settingsAgent.name, "Loading claude's settings…");
        render(settingsAgent, backAccepted, settings.defaults);
        expect(model.selectedOptions[0]?.text).toContain("inherited-model");
      }
      expect(picker.parentElement?.querySelector('[role="status"]')).toBeNull();
      expect(model.disabled).toBe(false);
      expect(document.activeElement).toBe(picker);
    },
  );

  it("shows loading beside Agent after an agent change with both pickers", async () => {
    const root = roots.create();
    const peer = { ...settingsAgent, name: "work" };
    const previous = existingTaskSettings({}, settingsAgent.name, "blank");
    const pending = changeAgent(previous, peer.name, "agent-write").state;
    const edit = settleAgent(observeAgent(pending, peer.name), "agent-write");
    roots.render(
      session(
        {
          status: "completed",
          agentName: peer.name,
          driver: "claude",
          taskType: "blank",
        },
        false,
        undefined,
        undefined,
        undefined,
        {
          settingsAgents: [settingsAgent, peer],
          settingsAgent: peer,
          onExistingAgentChange: vi.fn(),
          onExistingTaskTypeChange: vi.fn(),
          onExistingOverridesChange: vi.fn(),
          settings: {
            edit,
            loadingIdentity: "agent",
            typeChoice: { taskType: "blank", options: ["blank", "write_mode"] },
          },
        },
      ),
      root,
    );
    await clickDetails(root);
    const loading = root.querySelector(".task-settings-form [role='status']");
    expect(loading?.textContent).toBe("Loading work's settings…");
    expect(
      loading?.closest(".task-settings-field")?.querySelector("select")?.id,
    ).toMatch(/-agent$/);
    expect(
      root
        .querySelector('select[id$="-task-type"]')
        ?.closest(".task-settings-field")
        ?.querySelector("[role='status']"),
    ).toBeNull();
  });

  function renderTypeSettings(
    root: HTMLDivElement,
    {
      alive = false,
      choiceTaskType = "blank",
      options = ["blank", "write_mode", "conversation"],
      refusal,
      edit = existingTaskSettings({}, "claude", "blank"),
      onExistingTaskTypeChange = vi.fn(),
    }: {
      alive?: boolean;
      choiceTaskType?: string;
      options?: string[];
      refusal?: string;
      edit?: typeof settings.edit;
      onExistingTaskTypeChange?: ComponentProps<
        typeof SessionView
      >["onExistingTaskTypeChange"];
    } = {},
  ) {
    roots.render(
      session(
        {
          status: "completed",
          agentName: "claude",
          driver: "claude",
          taskType: edit.observedTaskType,
          alive,
        },
        false,
        undefined,
        undefined,
        undefined,
        {
          settingsAgent,
          settings: {
            defaults: { ...settings.defaults, taskType: choiceTaskType },
            typeChoice: { taskType: choiceTaskType, options, refusal },
            edit,
          },
          onExistingTaskTypeChange,
          onExistingOverridesChange: vi.fn(),
        },
      ),
      root,
    );
  }

  const typeSelect = (root: HTMLElement) =>
    Array.from(root.querySelectorAll("select")).find((select) =>
      Array.from(select.labels).some(
        (label) => label.textContent.trim() === "Type",
      ),
    );

  it("lists the server's task type choices and forwards the selected type", async () => {
    const root = roots.create();
    const onExistingTaskTypeChange = vi.fn();
    const options = ["blank", "write_mode", "conversation"];
    renderTypeSettings(root, { options, onExistingTaskTypeChange });
    await clickDetails(root);
    const picker = typeSelect(root)!;
    expect(picker.labels[0]?.textContent).toBe("Type");
    expect(Array.from(picker.options, (option) => option.value)).toEqual(
      options,
    );
    expect(picker.disabled).toBe(false);
    expect(root.querySelector(".task-panel-info")?.textContent).not.toContain(
      "Type",
    );
    await act(() => {
      picker.value = "write_mode";
      picker.dispatchEvent(new Event("change", { bubbles: true }));
    });
    expect(onExistingTaskTypeChange).toHaveBeenCalledExactlyOnceWith(
      7,
      "write_mode",
    );
  });

  it.each([
    { alive: true, reason: "End the task to change" },
    {
      refusal: "The agent cannot receive a new system prompt",
      reason: "The agent cannot receive a new system prompt",
    },
  ])(
    "locks the task type picker with the reason $reason",
    async ({ reason, ...props }) => {
      const root = roots.create();
      renderTypeSettings(root, props);
      await clickDetails(root);
      const picker = typeSelect(root)!;
      expect(picker.disabled).toBe(true);
      expect(picker.closest(".task-settings-field")?.textContent).toContain(
        reason,
      );
    },
  );

  it.each([[], ["blank"]].map((options) => ({ options })))(
    "shows the static type for choices $options",
    async ({ options }) => {
      const root = roots.create();
      renderTypeSettings(root, { options });
      await clickDetails(root);
      expect(typeSelect(root)).toBeUndefined();
      const info = root.querySelector(".task-panel-info")?.textContent;
      expect(info).toContain("Type");
      expect(info).toContain("blank");
    },
  );

  it("shows an observed SwitchMode destination missing from the cached choices", async () => {
    const root = roots.create();
    const options = ["blank", "write_mode"];
    renderTypeSettings(root, { options });
    await clickDetails(root);
    const picker = typeSelect(root)!;
    const edit = observeTaskType(
      existingTaskSettings({}, "claude", "blank"),
      "isolated",
    );
    renderTypeSettings(root, { options, edit });
    expect(typeSelect(root)).toBe(picker);
    expect(picker.value).toBe("isolated");
    expect(picker.disabled).toBe(true);
    expect(
      picker.parentElement?.querySelector('[role="status"]')?.textContent,
    ).toBe("Loading isolated's settings…");
  });

  it("locks a cached worktree exemption until the new type's choices arrive", async () => {
    const root = roots.create();
    const options = ["blank", "write_mode", "isolated"];
    const initial = existingTaskSettings({}, "claude", "isolated");
    renderTypeSettings(root, {
      choiceTaskType: "isolated",
      options,
      edit: initial,
    });
    await clickDetails(root);
    const picker = typeSelect(root)!;
    const pending = changeTaskType(initial, "blank", "type").state;
    const edit = settleTaskType(observeTaskType(pending, "blank"), "type");
    renderTypeSettings(root, { choiceTaskType: "isolated", options, edit });
    expect(typeSelect(root)).toBe(picker);
    expect(picker.value).toBe("blank");
    expect(picker.disabled).toBe(true);
    renderTypeSettings(root, { options: ["blank", "write_mode"], edit });
    expect(typeSelect(root)).toBe(picker);
    expect(picker.disabled).toBe(false);
    expect(Array.from(picker.options, (option) => option.value)).toEqual([
      "blank",
      "write_mode",
    ]);
  });

  it("disables override controls while a type change is pending", async () => {
    const root = roots.create();
    const edit = changeTaskType(
      existingTaskSettings({}, "claude", "blank"),
      "write_mode",
      "type",
    ).state;
    renderTypeSettings(root, { edit });
    await clickDetails(root);
    const picker = typeSelect(root)!;
    expect(picker.value).toBe("write_mode");
    expect(picker.closest(".task-settings-field")?.textContent).toContain(
      "Switching to write_mode…",
    );
    expect(picker.disabled).toBe(false);
    expect(
      root.querySelector<HTMLSelectElement>('select[id$="-model_class"]')
        ?.disabled,
    ).toBe(true);
  });

  it("renders a rejected type write beside the picker", async () => {
    const root = roots.create();
    const { state } = changeTaskType(
      existingTaskSettings({}, "claude", "blank"),
      "write_mode",
      "type",
    );
    const message =
      "Task type 'write_mode' needs a worktree, and this task has none";
    renderTypeSettings(root, { edit: settleTaskType(state, "type", message) });
    await clickDetails(root);
    const picker = typeSelect(root)!;
    expect(picker.value).toBe("blank");
    expect(picker.closest(".task-settings-field")?.textContent).toContain(
      message,
    );
  });

  it("keeps the import preview details and opens the editor only after import", async () => {
    const root = roots.create();
    const requestTaskSettings = vi.fn();
    const render = (
      status: TaskState["status"],
      defaults = settings.defaults,
    ) => {
      roots.render(
        session(
          {
            status,
            actionRefusals:
              status === "importable"
                ? {
                    ...testTaskActionRefusals,
                    configure: "Import this session before using task commands",
                    overrides: "Import this session before using task commands",
                    promote: null,
                  }
                : testTaskActionRefusals,
          },
          false,
          undefined,
          undefined,
          undefined,
          {
            settingsAgent,
            settings: { ...settings, defaults },
            requestTaskSettings,
            onExistingOverridesChange: vi.fn(),
          },
        ),
        root,
      );
    };
    const form = () =>
      root.querySelector('fieldset[aria-label="Task settings"]');
    render("importable");
    await clickDetails(root);
    expect(root.querySelector(".task-panel")?.textContent).toContain("Info");
    expect(requestTaskSettings).not.toHaveBeenCalled();
    expect(form()).toBeNull();

    render("completed");
    expect(requestTaskSettings).toHaveBeenCalledExactlyOnceWith(7);
    expect(form()).not.toBeNull();

    roots.render(
      session(
        { status: "completed", taskType: "other" },
        false,
        undefined,
        undefined,
        undefined,
        {
          settingsAgent,
          settings: { edit: settings.edit },
          requestTaskSettings,
          onExistingOverridesChange: vi.fn(),
        },
      ),
      root,
    );
    expect(form()?.querySelector("select")?.disabled).toBe(true);
  });

  it("refreshes disk usage when a turn ends with the task panel open", async () => {
    const root = roots.create();
    const requestDiskUsage = vi.fn();
    const render = (isProcessing: boolean) => {
      roots.render(
        session(
          { firstSubmissionAccepted: true, isProcessing },
          false,
          undefined,
          undefined,
          undefined,
          { requestDiskUsage },
        ),
        root,
      );
    };

    render(false);
    expect(requestDiskUsage).not.toHaveBeenCalled();
    await clickDetails(root);
    expect(requestDiskUsage).toHaveBeenCalledExactlyOnceWith(7);
    render(true);
    expect(requestDiskUsage).toHaveBeenCalledTimes(1);
    render(false);
    expect(requestDiskUsage.mock.calls).toEqual([[7], [7]]);
    render(false);
    await clickDetails(root);
    render(true);
    render(false);
    expect(requestDiskUsage).toHaveBeenCalledTimes(2);
  });

  it("refreshes the open disk reading when an idle session stops", async () => {
    const root = roots.create();
    const requestDiskUsage = vi.fn();
    const render = (alive: boolean) => {
      roots.render(
        session(
          { firstSubmissionAccepted: true, isProcessing: false, alive },
          false,
          undefined,
          undefined,
          undefined,
          { requestDiskUsage },
        ),
        root,
      );
    };

    render(true);
    await clickDetails(root);
    expect(requestDiskUsage.mock.calls).toEqual([[7]]);
    render(false);
    expect(requestDiskUsage.mock.calls).toEqual([[7], [7]]);
  });

  it("refreshes the open disk reading after archive and unarchive complete", async () => {
    const root = roots.create();
    const requestDiskUsage = vi.fn();
    const render = (archived: boolean, archiving: boolean) => {
      roots.render(
        session(
          { firstSubmissionAccepted: true, archived, archiving },
          false,
          undefined,
          undefined,
          undefined,
          { requestDiskUsage },
        ),
        root,
      );
    };

    render(false, false);
    await clickDetails(root);
    expect(requestDiskUsage.mock.calls).toEqual([[7]]);
    render(false, true);
    expect(requestDiskUsage.mock.calls).toEqual([[7]]);
    render(true, false);
    expect(requestDiskUsage.mock.calls).toEqual([[7], [7]]);
    render(true, true);
    expect(requestDiskUsage.mock.calls).toEqual([[7], [7]]);
    render(false, false);
    expect(requestDiskUsage.mock.calls).toEqual([[7], [7], [7]]);
  });

  it("shows the same pending cleanup after closing and reopening the panel", async () => {
    const root = roots.create();
    let diskCleanup: TaskState["diskCleanup"] = null;
    let cleanupRefusal: string | null = null;
    const render = () => {
      roots.render(
        session(
          {
            firstSubmissionAccepted: true,
            actionRefusals: {
              ...testTaskActionRefusals,
              disk_cleanup: cleanupRefusal,
            },
            diskUsage: {
              requestId: "reading",
              pending: false,
              queued: false,
              view: diskUsageView,
            },
            diskCleanup,
          },
          false,
          undefined,
          undefined,
          undefined,
          { requestDiskCleanup },
        ),
        root,
      );
    };
    const requestDiskCleanup = vi.fn(() => {
      diskCleanup = { pending: true };
    });
    const button = () =>
      [...root.querySelectorAll<HTMLButtonElement>(".task-panel button")].find(
        (element) => /Request cleanup|Requesting…/.test(element.textContent),
      );

    render();
    await clickDetails(root);
    await act(() => {
      button()!.click();
    });
    render();
    await clickDetails(root);
    expect(button()).toBeUndefined();
    await clickDetails(root);
    expect(button()?.textContent).toBe("Requesting…");
    expect(button()?.disabled).toBe(true);
    expect(requestDiskCleanup).toHaveBeenCalledExactlyOnceWith(7);

    diskCleanup = { pending: false, error: "Task is busy" };
    render();
    expect(button()?.disabled).toBe(false);
    expect(
      root.querySelector(".task-panel .task-settings-note")?.textContent,
    ).toBe("Task is busy");

    cleanupRefusal = "Task is paused";
    render();
    expect(button()).toMatchObject({
      disabled: true,
      title: cleanupRefusal,
      textContent: "Request cleanup",
    });
  });

  it.each([
    { name: "live", alive: true, status: "active", editor: false },
    {
      name: "sleeping with preview",
      alive: false,
      status: "sleeping",
      editor: false,
    },
    {
      name: "sleeping with template editor",
      alive: false,
      status: "sleeping",
      editor: true,
    },
  ] as const)(
    "preserves the open settings structure while paused on a $name task",
    async ({ alive, status, editor }) => {
      const root = roots.create();
      const settingsSnapshot = {
        ...settings,
        defaults: {
          ...settings.defaults,
          values: { ...defaults, allow_privileged_overrides: editor },
        },
      };
      const render = (paused: boolean) => {
        roots.render(
          session(
            {
              alive,
              status,
              paused,
              actionRefusals: {
                ...testTaskActionRefusals,
                overrides: paused ? "Task is paused" : null,
              },
            },
            false,
            undefined,
            undefined,
            undefined,
            {
              settingsAgent,
              settings: settingsSnapshot,
              onExistingOverridesChange: vi.fn(),
            },
          ),
          root,
        );
      };
      const fieldset = () =>
        root.querySelector<HTMLFieldSetElement>(
          'fieldset[aria-label="Task settings"]',
        )!;
      const edit = () =>
        [...fieldset().querySelectorAll("button")].find(
          (button) => button.textContent === "Edit template",
        )!;
      const template = () =>
        fieldset().querySelector<HTMLTextAreaElement>(
          'textarea[aria-label="Prompt template"]',
        );

      render(false);
      await clickDetails(root);
      if (editor) {
        await act(() => {
          edit().click();
        });
        expect(template()).toMatchObject({ disabled: false });
      }
      const unpausedLayout = structure(fieldset());
      expect(fieldset().disabled).toBe(false);

      render(true);
      expect(fieldset()).toMatchObject({
        disabled: true,
        title: "Task is paused",
      });
      expect(structure(fieldset())).toEqual(unpausedLayout);
      expect(fieldset().querySelector(".task-settings-form-reason")).toBeNull();
      if (editor) expect(template()).toMatchObject({ disabled: true });

      render(false);
      expect(fieldset().disabled).toBe(false);
      expect(structure(fieldset())).toEqual(unpausedLayout);
      if (editor) {
        expect(template()).toMatchObject({ disabled: false });
        expect(edit().getAttribute("aria-pressed")).toBe("true");
      }
    },
  );

  it("requests settings on open and on task updates while open", async () => {
    const root = roots.create();
    const requestTaskSettings = vi.fn();
    const render = (state: Partial<TaskState>) => {
      roots.render(
        session(state, false, undefined, undefined, undefined, {
          settingsAgent,
          requestTaskSettings,
        }),
        root,
      );
    };

    render({});
    expect(requestTaskSettings).not.toHaveBeenCalled();
    await clickDetails(root);
    expect(requestTaskSettings).toHaveBeenCalledExactlyOnceWith(7);

    render({ overrides: { effort: "high" } });
    expect(requestTaskSettings.mock.calls).toEqual([[7], [7]]);

    await clickDetails(root);
    render({ overrides: { effort: "low" } });
    expect(requestTaskSettings).toHaveBeenCalledTimes(2);
  });

  it.each(["defaults", "agent"] as const)(
    "waits for %s before rendering existing settings with inherited values and overrides",
    async (missing) => {
      const root = roots.create();
      const render = (ready: boolean) => {
        roots.render(
          session({}, false, undefined, undefined, undefined, {
            settingsAgent:
              ready || missing !== "agent" ? settingsAgent : undefined,
            settings: ready || missing !== "defaults" ? settings : undefined,
            onExistingOverridesChange: vi.fn(),
          }),
          root,
        );
      };
      const form = () =>
        root.querySelector('fieldset[aria-label="Task settings"]');

      render(false);
      await clickDetails(root);
      expect(form()).toBeNull();
      render(true);
      expect(
        form()?.querySelector("select")?.selectedOptions[0]?.text,
      ).toContain("inherited-model");
      expect(
        form()?.querySelector<HTMLInputElement>(
          'input[placeholder="Default: medium"]',
        )?.value,
      ).toBe("high");
    },
  );

  it("allows editing the title while the task is alive and its settings are locked", async () => {
    const root = roots.create();
    const onSetTaskTitle = vi.fn();
    roots.render(
      session(
        {
          alive: true,
          title: "Running task",
          // The model and effort controls lock while the driver applies a pair.
          liveModel: { model: "running", effort: "", status: "applying" },
        },
        false,
        undefined,
        undefined,
        undefined,
        {
          settingsAgent,
          settings,
          onExistingOverridesChange: vi.fn(),
          onSetTaskTitle,
        },
      ),
      root,
    );

    await act(() => {
      root.querySelector<HTMLButtonElement>("button.task-bar-title")!.click();
    });
    const form = root.querySelector('fieldset[aria-label="Task settings"]')!;
    expect(form.querySelector("select")?.disabled).toBe(true);
    const title = root.querySelector<HTMLInputElement>(
      ".task-panel-title input",
    )!;
    expect(title.value).toBe("Running task");
    expect(title.disabled).toBe(false);
    await act(() => {
      title.value = "Renamed task";
      title.dispatchEvent(new Event("input", { bubbles: true }));
    });
    await act(() => {
      root
        .querySelector<HTMLButtonElement>(
          '.task-panel-title button[type="submit"]',
        )!
        .click();
    });
    expect(onSetTaskTitle).toHaveBeenCalledExactlyOnceWith(
      7,
      "Renamed task",
      expect.any(Function),
    );
  });

  it("uses the inherited prompt source and hides the stale preview during reset", async () => {
    const root = roots.create();
    const onExistingOverridesChange = vi.fn(
      (_tid: number, desiredOverrides: typeof edit.desiredOverrides) => {
        render(desiredOverrides);
      },
    );
    const savedOverride = { system_prompt_template: "Saved template source" };
    const edit = existingTaskSettings(savedOverride, "claude", "");
    const render = (desiredOverrides: typeof edit.desiredOverrides) => {
      roots.render(
        session({}, false, undefined, undefined, undefined, {
          settingsAgent,
          settings: {
            defaults: {
              agentName: settingsAgent.name,
              taskType: "",
              values: {
                ...defaults,
                allow_privileged_overrides: true,
                system_prompt_template: "Inherited template source",
              },
            },
            edit: { ...edit, desiredOverrides },
          },
          settingsPrompts: {
            type: "task_prompts",
            tid: 7,
            first_message: { outcome: "none" },
            first_message_template: "",
            system_prompt: {
              outcome: "rendered",
              text: "Saved rendered preview",
            },
            system_prompt_template: savedOverride.system_prompt_template,
          },
          onExistingOverridesChange,
        }),
        root,
      );
    };
    const click = (name: string) =>
      act(() => {
        [...root.querySelectorAll("button")]
          .find(
            (button) =>
              button.textContent === name ||
              button.getAttribute("aria-label") === name,
          )!
          .click();
      });
    const template = () =>
      root.querySelector<HTMLTextAreaElement>(
        'textarea[aria-label="Prompt template"]',
      );
    render(savedOverride);
    await clickDetails(root);
    expect(root.textContent).toContain("Saved rendered preview");
    await click("Edit template");
    expect(template()?.value).toBe("Saved template source");
    await click("Preview");
    await click("Reset template");
    expect(onExistingOverridesChange).toHaveBeenCalledExactlyOnceWith(7, {});
    expect(root.querySelector(".task-settings-prompt pre")?.textContent).toBe(
      "Inherited template source",
    );
    expect(root.textContent).not.toContain("Saved rendered preview");
    expect(root.textContent).not.toContain("Waiting for prompt preview");
    await click("Edit template");
    expect(template()?.value).toBe("Inherited template source");
  });

  it.each(["escape", "task switch"] as const)(
    "discards a dirty effort field on %s without committing",
    async (action) => {
      const root = roots.create();
      const onExistingOverridesChange = vi.fn();
      const render = (isActive: boolean) => {
        roots.render(
          session({}, false, undefined, undefined, undefined, {
            isActive,
            settingsAgent,
            settings,
            onExistingOverridesChange,
          }),
          root,
        );
      };
      const panel = () => root.querySelector(".task-panel");
      const effort = () =>
        root.querySelector<HTMLInputElement>(
          'input[placeholder="Default: medium"]',
        )!;
      render(true);
      await clickDetails(root);
      const control = effort();
      await act(() => {
        control.focus();
        control.value = "low";
        control.dispatchEvent(new Event("input", { bubbles: true }));
      });
      if (action === "escape") {
        const escape = () =>
          act(() => {
            control.dispatchEvent(
              new KeyboardEvent("keydown", { key: "Escape", bubbles: true }),
            );
          });
        await escape();
        expect(panel()).not.toBeNull();
        expect(control.value).toBe("high");
        expect(onExistingOverridesChange).not.toHaveBeenCalled();
        await escape();
      } else {
        render(false);
        await act(() => {
          control.dispatchEvent(new FocusEvent("blur"));
        });
      }
      expect(panel()).toBeNull();
      expect(onExistingOverridesChange).not.toHaveBeenCalled();
      render(true);
      await clickDetails(root);
      expect(effort().value).toBe("high");
    },
  );

  it("marks the toggle for an override but clears it when only a title remains", () => {
    const root = roots.create();
    const state = { title: "An existing title" };
    const toggle = () => root.querySelector(".task-bar-panel-toggle")!;
    const modified = () => toggle().hasAttribute("data-modified");

    roots.render(session(state), root);
    expect(modified()).toBe(false);
    expect(toggle().getAttribute("aria-label")).toBe("Task details");
    roots.render(session({ ...state, overrides: { read_only: false } }), root);
    expect(modified()).toBe(true);
    expect(toggle().getAttribute("aria-label")).toBe(
      "Task details — custom settings",
    );
    roots.render(session({ ...state, overrides: {} }), root);
    expect(modified()).toBe(false);
  });
});

it("explains browse-only access on failed, non-resumable tasks", () => {
  const root = roots.create();
  const priorError = "Agent exited before session startup";
  roots.render(
    session({
      status: "failed",
      error: priorError,
      alive: false,
      resumable: false,
      browseOnly: true,
      historyLoaded: true,
    }),
    root,
  );
  expect(root.querySelector(".input-textarea")).toBeNull();
  expect(root.textContent).toContain(priorError);
  expect(root.textContent).toContain(BROWSE_ONLY_REASON);
});

it("renders an enabled composer for an interactive virtual task", () => {
  const root = document.createElement("div");
  root.innerHTML = renderToString(
    session({
      alive: true,
      historyLoaded: true,
      parentTid: 1,
      resourceKind: "codex_thread",
      actionRefusals: testTaskActionRefusals,
    }),
  );

  const input = root.querySelector<HTMLTextAreaElement>(".input-textarea");
  expect(input?.disabled).toBe(false);
});

it.each([
  { send: true, draft: false },
  { send: false, draft: true },
])(
  "renders the resource composer according to draft admission with send=$send and draft=$draft",
  ({ send, draft }) => {
    const root = document.createElement("div");
    root.innerHTML = renderToString(
      session({
        alive: true,
        historyLoaded: true,
        parentTid: 1,
        resourceKind: draft ? "opencode_session" : "codex_thread",
        actionRefusals: {
          ...testTaskActionRefusals,
          send: send ? null : "The owning task is paused",
          draft: draft ? null : "Draft editing is unavailable",
        },
      }),
    );

    const notice = root.querySelector(".resume-bar");
    if (draft) {
      expect(notice).toBeNull();
      expect(root.querySelector(".input-textarea")).not.toBeNull();
      expect(root.querySelector(".btn-send")).toMatchObject({
        disabled: true,
        title: "The owning task is paused",
      });
    } else {
      expect(notice?.textContent).toContain("Codex child thread");
      expect(notice?.textContent).not.toContain("read-only");
    }
  },
);

it("shows the read-only resource notice and links to the whole-session owner", () => {
  const owner = makeTaskState(1, false, false, "Original session");
  const parent = {
    ...makeTaskState(2),
    parentTid: 1,
    resourceKind: "claude_subagent" as const,
  };
  const root = document.createElement("div");
  root.innerHTML = renderToString(
    session(
      {
        historyLoaded: true,
        parentTid: 2,
        resourceKind: "claude_subagent",
        actionRefusals: {
          ...testTaskActionRefusals,
          send: "Sending is unavailable",
          draft: "Draft editing is unavailable",
        },
      },
      false,
      undefined,
      undefined,
      undefined,
      {},
      new Map([
        ["1", owner],
        ["2", parent],
      ]),
    ),
  );

  const link = root.querySelector('[data-testid="resource-owner-link"]');
  expect(link?.getAttribute("href")).toBe("/task/1");
  expect(link?.textContent).toContain("Original session");
  expect(link?.parentElement?.textContent).toContain("read-only");
  expect(root.querySelector("textarea")).toBeNull();
});

it.each([
  { processing: false, refusal: null },
  { processing: true, refusal: null },
  { processing: true, refusal: "The owning task is paused" },
])(
  "shows the read-only subagent Interrupt according to processing and refusal (%j)",
  ({ processing, refusal }) => {
    const root = document.createElement("div");
    root.innerHTML = renderToString(
      session({
        historyLoaded: true,
        isProcessing: processing,
        parentTid: 1,
        resourceKind: "claude_subagent",
        actionRefusals: {
          ...testTaskActionRefusals,
          send: "Sending is unavailable",
          draft: "Draft editing is unavailable",
          interrupt: refusal,
        },
      }),
    );
    const button = root.querySelector<HTMLButtonElement>(".resume-bar button");
    if (processing) {
      expect(button?.textContent).toBe("Interrupt");
      expect(button?.disabled).toBe(refusal !== null);
      expect(button?.getAttribute("title")).toBe(refusal);
    } else expect(button).toBeNull();
    expect(root.querySelector("textarea")).toBeNull();
  },
);

describe("inline suggestions in the live transcript", () => {
  const payload = "do `x`";

  async function mount(isProcessing = false, paused = false) {
    const root = roots.create();
    const onSend = vi.fn<ComponentProps<typeof SessionView>["onSend"]>(
      () => true,
    );
    const ordinaryDraftStore = modelDraftStore();
    const store = new TaskStore();
    const uuid = crypto.randomUUID();
    await act(() => {
      roots.render(
        session(
          {
            uuid,
            alive: true,
            historyLoaded: true,
            isProcessing,
            paused,
            actionRefusals: {
              ...testTaskActionRefusals,
              send: paused ? "Task is paused" : null,
            },
            messages: [
              {
                id: "reply",
                type: "assistant",
                content: [],
                blockIds: ["text"],
              },
            ],
            blocks: new Map([
              [
                "text",
                {
                  itemId: "text",
                  type: "text",
                  text: "Want me to <suggestion>do `x`</suggestion>?",
                  completed: true,
                  creationOrder: 0,
                },
              ],
            ]),
          },
          false,
          undefined,
          undefined,
          undefined,
          { onSend, ordinaryDraftStore },
          undefined,
          store,
        ),
        root,
      );
    });
    const chip = root.querySelector<HTMLElement>(
      '.assistant-message .markdown [role="button"]',
    )!;
    const textarea = root.querySelector("textarea")!;
    expect(chip).not.toBeNull();
    expect(textarea).not.toBeNull();
    return {
      root,
      chip,
      textarea,
      onSend,
    };
  }

  it.each(["click", "Enter", " "])(
    "sends the exact body on %j",
    async (action) => {
      const { chip, onSend } = await mount();
      expect(chip.tabIndex).toBe(0);
      expect(chip.getAttribute("aria-disabled")).toBe("false");

      await act(() => {
        if (action === "click") chip.click();
        else
          chip.dispatchEvent(
            new KeyboardEvent("keydown", { key: action, bubbles: true }),
          );
      });

      expect(onSend.mock.calls.map(([, text]) => text)).toEqual([payload]);
    },
  );

  it.each([false, true])(
    "fills and focuses the composer on shift-click with paused=%s",
    async (paused) => {
      const { chip, textarea, onSend } = await mount(false, paused);
      await act(() => {
        chip.dispatchEvent(
          new MouseEvent("click", { bubbles: true, shiftKey: true }),
        );
      });

      expect(textarea.value).toBe(payload);
      expect(document.activeElement).toBe(textarea);
      expect(onSend).not.toHaveBeenCalled();
    },
  );

  it.each(["fill", "drag"] as const)(
    "sends edited composer text after %s",
    async (action) => {
      const { root, chip, textarea, onSend } = await mount();
      const enterText = (text: string, inputType: string) => {
        textarea.value = text;
        textarea.dispatchEvent(
          new InputEvent("input", { bubbles: true, inputType }),
        );
      };
      if (action === "fill") {
        await act(() => {
          chip.dispatchEvent(
            new MouseEvent("click", {
              bubbles: true,
              shiftKey: true,
            }),
          );
        });
        expect(textarea.value).toBe(payload);
      } else {
        const transfer = {
          setData: vi.fn(),
          effectAllowed: "uninitialized",
          dropEffect: "copy",
        };
        await act(() => {
          chip.dispatchEvent(
            Object.assign(new Event("dragstart", { bubbles: true }), {
              dataTransfer: transfer,
            }),
          );
          enterText(payload, "insertFromDrop");
          chip.dispatchEvent(
            Object.assign(new Event("dragend", { bubbles: true }), {
              dataTransfer: transfer,
            }),
          );
        });
        expect(transfer.setData).toHaveBeenCalledExactlyOnceWith(
          "text/plain",
          payload,
        );
      }
      const edited = "  " + payload + " again  ";
      await act(() => {
        enterText(edited, "insertText");
      });
      expect(onSend).not.toHaveBeenCalled();
      await act(() => {
        root.querySelector<HTMLButtonElement>(".btn-send")!.click();
      });
      expect(onSend.mock.calls.map(([, text]) => text)).toEqual([edited]);
    },
  );

  const selectedText = "Want me to";
  const quotedReply = `> ${selectedText}\n\n`;
  const pastedReply = "Pasted reply";

  function shortcutDraft(root: HTMLElement, shortcut: "quote" | "paste") {
    const conversation = root.querySelector(".assistant-message .markdown p")!;
    if (shortcut === "quote") {
      const selection = window.getSelection()!;
      const text = conversation.firstChild!;
      selection.setBaseAndExtent(text, 0, text, selectedText.length);
      try {
        conversation.dispatchEvent(
          new KeyboardEvent("keydown", {
            key: "r",
            bubbles: true,
            cancelable: true,
          }),
        );
      } finally {
        selection.removeAllRanges();
      }
    } else {
      const event = new Event("paste", { bubbles: true, cancelable: true });
      Object.defineProperty(event, "clipboardData", {
        value: {
          getData: (type: string) => (type === "text" ? pastedReply : ""),
        },
      });
      conversation.dispatchEvent(event);
    }
  }

  it.each(["quote", "paste"] as const)(
    "sends a draft started with the %s shortcut",
    async (shortcut) => {
      const { root, textarea, onSend } = await mount();
      const draft = shortcut === "quote" ? quotedReply : pastedReply;
      await act(() => {
        shortcutDraft(root, shortcut);
      });
      expect(textarea.value).toBe(draft);
      expect(onSend).not.toHaveBeenCalled();

      expect(root.querySelector("textarea")).toBe(textarea);
      await act(() => {
        root.querySelector<HTMLButtonElement>(".btn-send")!.click();
      });
      expect(onSend.mock.calls.map(([, text]) => text)).toEqual([draft]);
    },
  );

  function inputDraft(
    textarea: HTMLTextAreaElement,
    value: string,
    inputType = "insertText",
  ) {
    textarea.value = value;
    textarea.dispatchEvent(
      new InputEvent("input", { bubbles: true, inputType }),
    );
  }

  function dropChip(
    chip: HTMLElement,
    textarea: HTMLTextAreaElement,
    value: string,
  ) {
    const dataTransfer = {
      setData: vi.fn(),
      effectAllowed: "uninitialized",
      dropEffect: "copy",
    };
    chip.dispatchEvent(
      Object.assign(new Event("dragstart", { bubbles: true }), {
        dataTransfer,
      }),
    );
    inputDraft(textarea, value, "insertFromDrop");
    chip.dispatchEvent(
      Object.assign(new Event("dragend", { bubbles: true }), { dataTransfer }),
    );
  }

  it("sends a draft after a chip is dropped into existing text", async () => {
    const { root, chip, textarea, onSend } = await mount();
    await act(() => {
      inputDraft(textarea, "My reply");
    });
    const edited = "My reply " + payload;
    await act(() => {
      dropChip(chip, textarea, edited);
    });
    expect(textarea.value).toBe(edited);
    await act(() => {
      root.querySelector<HTMLButtonElement>(".btn-send")!.click();
    });
    expect(onSend.mock.calls.map(([, text]) => text)).toEqual([edited]);
  });

  it("sends the new draft after clearing the previous draft", async () => {
    const { root, textarea, onSend } = await mount();
    await act(() => {
      inputDraft(textarea, "My first reply");
    });
    await act(() => {
      inputDraft(textarea, "", "deleteContentBackward");
    });
    expect(textarea.value).toBe("");
    await act(() => {
      inputDraft(textarea, "My second reply");
    });
    await act(() => {
      root.querySelector<HTMLButtonElement>(".btn-send")!.click();
    });
    expect(onSend.mock.calls.map(([, text]) => text)).toEqual([
      "My second reply",
    ]);
  });

  it.each(["idle", "draft", "busy", "paused"])(
    "keeps the chip draggable when %s",
    async (state) => {
      const { chip, textarea, onSend } = await mount(
        state === "busy",
        state === "paused",
      );
      if (state === "draft") {
        await act(() => {
          textarea.value = "draft";
          textarea.dispatchEvent(
            new InputEvent("input", { bubbles: true, inputType: "insertText" }),
          );
        });
      }

      expect(chip.getAttribute("aria-disabled")).toBe(String(state !== "idle"));
      if (state !== "idle") {
        await act(() => {
          chip.click();
        });
        expect(onSend).not.toHaveBeenCalled();
      }

      const transfer = { setData: vi.fn(), effectAllowed: "uninitialized" };
      expect(chip.draggable).toBe(true);
      chip.dispatchEvent(
        Object.assign(new Event("dragstart", { bubbles: true }), {
          dataTransfer: transfer,
        }),
      );
      expect(transfer.setData.mock.calls).toEqual([["text/plain", payload]]);
      expect(transfer.effectAllowed).toBe("copy");
    },
  );
});

it.each(["browse-only", "subagent", "failed"] as const)(
  "shows a suggestion label as plain prose in a %s task",
  async (kind) => {
    const root = roots.create();
    await act(() => {
      roots.render(
        session({
          alive: false,
          historyLoaded: true,
          status: "failed",
          browseOnly: kind === "browse-only",
          error: kind === "failed" ? "Agent failed" : undefined,
          ...(kind === "subagent"
            ? {
                resourceKind: "claude_subagent" as const,
                parentTid: 1,
                actionRefusals: {
                  ...testTaskActionRefusals,
                  send: "Sending is unavailable",
                  draft: "Draft editing is unavailable",
                },
              }
            : {}),
          messages: [
            { id: "reply", type: "assistant", content: [], blockIds: ["text"] },
          ],
          blocks: new Map([
            [
              "text",
              {
                itemId: "text",
                type: "text",
                text: "Try <suggestion>do `x`</suggestion>.",
                completed: true,
                creationOrder: 0,
              },
            ],
          ]),
        }),
        root,
      );
    });
    const paragraph = root.querySelector(".assistant-message .markdown p");
    expect(paragraph?.textContent).toBe("Try do x.");
    expect(root.querySelector("textarea")).toBeNull();
    expect(paragraph?.querySelector(".suggestion-chip")).toBeNull();
  },
);

it("opens and keeps the file viewer open for an untracked agy read_file path", async () => {
  const fetchSpy = vi
    .spyOn(globalThis, "fetch")
    .mockResolvedValue(new Response("hello\n", { status: 200 }));
  onTestFinished(() => {
    fetchSpy.mockRestore();
  });
  const root = roots.create();
  await act(() => {
    roots.render(
      session({
        driver: "agy",
        historyLoaded: true,
        messages: [
          {
            id: "msg-1",
            type: "assistant",
            content: [],
            blockIds: ["read-1"],
          },
        ],
        blocks: new Map([
          [
            "read-1",
            {
              itemId: "read-1",
              type: "tool_use",
              toolUseId: "read-1",
              name: "read_file",
              driver: "agy",
              text: "",
              input: { Path: "/workspace/untracked.txt" },
              completed: true,
              creationOrder: 0,
              result: {
                toolUseId: "read-1",
                content: "Showing lines 1-1 of 1\n1: hello",
                isError: false,
              },
            },
          ],
        ]),
      }),
      root,
    );
  });

  const button = root.querySelector<HTMLButtonElement>(
    ".tool-header .tool-view-file",
  );
  expect(button).not.toBeNull();
  await act(() => {
    button!.click();
  });

  expect(root.querySelector(".file-viewer")).not.toBeNull();
  expect(root.querySelector(".file-viewer")?.textContent).toContain(
    "untracked.txt",
  );
});

it.each([
  "missing",
  "loaded",
  "view source",
  "expand",
  "epoch reset",
  "stale generation",
] as const)(
  "handles a question-event jump with %s history",
  async (scenario) => {
    const root = roots.create();
    const store = new TaskStore();
    const uuid = crypto.randomUUID();
    const scrollTargets: (string | null)[] = [];
    const scrollDescriptor = Object.getOwnPropertyDescriptor(
      Element.prototype,
      "scrollIntoView",
    );
    Object.defineProperty(Element.prototype, "scrollIntoView", {
      configurable: true,
      value(this: Element) {
        scrollTargets.push(this.getAttribute("data-outline-key"));
      },
    });
    onTestFinished(() => {
      if (scrollDescriptor)
        Object.defineProperty(
          Element.prototype,
          "scrollIntoView",
          scrollDescriptor,
        );
      else Reflect.deleteProperty(Element.prototype, "scrollIntoView");
    });

    const ref = { qid: 42, event: "question_received" } as const;
    const target = {
      id: "delivery",
      type: "user" as const,
      seq: 4,
      content: [{ type: "text" as const, text: "May I proceed?" }],
    };
    const windowStart =
      scenario === "expand" || scenario === "epoch reset" ? 10 : 0;
    const sourceRow = "ask-source";
    const askBlock = "ask-block";
    const sourceState: Partial<TaskState> = {
      messages: [
        {
          id: sourceRow,
          type: "assistant",
          content: [],
          seq: 4,
          blockIds: [askBlock],
          rawSource: { type: "item/started", item_id: askBlock },
        },
      ],
      blocks: new Map([
        [
          askBlock,
          {
            itemId: askBlock,
            type: "tool_use",
            name: "Ask",
            toolServer: "cydo",
            text: "",
            completed: false,
            creationOrder: 0,
            originSeq: 4,
          },
        ],
      ]),
    };
    const initial: Partial<TaskState> = {
      uuid,
      historyLoaded: true,
      historyLength: 20,
      historyWindowStart: windowStart,
      historyCheckpoint: {
        epoch: "first",
        generation: 1,
        length: 20,
        window_start: windowStart,
      },
      messages: windowStart ? [] : [target],
      ...(scenario === "view source" ? sourceState : {}),
    };
    const locateQuestionEvent = vi.fn<
      NonNullable<ComponentProps<typeof SessionView>["locateQuestionEvent"]>
    >(() => true);
    const consumeQuestionEvent = vi.fn();
    const publish = (update: Partial<TaskState>) => {
      store.publish([[uuid, { ...store.getTask(uuid)!, ...update }]], "always");
    };
    const onExpandHistory = vi.fn(() => {
      publish({ historyRequests: ["expand"] });
    });
    const props = {
      locateQuestionEvent,
      consumeQuestionEvent,
      onExpandHistory,
      questionEventSearch: "?qid=42&event=question_received",
    };
    const location = {
      type: "question_event_location",
      tid: 7,
      event: ref,
      origin: scenario === "missing" ? null : 4,
      epoch: "first",
      generation: 1,
      length: 20,
    } as const;

    roots.render(
      session(
        initial,
        false,
        undefined,
        undefined,
        undefined,
        props,
        undefined,
        store,
      ),
      root,
    );
    expect(locateQuestionEvent).toHaveBeenCalledExactlyOnceWith(
      7,
      ref,
      expect.any(String),
    );
    if (scenario === "view source") {
      await act(() => {
        root.querySelector<HTMLButtonElement>('[title="View source"]')!.click();
      });
      expect(
        root.querySelector(".show-source")?.getAttribute("data-outline-key"),
      ).toBe(sourceRow);
      expect(root.querySelector(`[data-outline-key="${askBlock}"]`)).toBeNull();
    }
    function reply(generation: number, callIndex = 0) {
      roots.render(
        session(
          store.getTask(uuid),
          false,
          undefined,
          undefined,
          undefined,
          {
            ...props,
            questionEventLocation: {
              ...location,
              generation,
              correlation_id: locateQuestionEvent.mock.calls[callIndex]![2],
            },
          },
          undefined,
          store,
        ),
        root,
      );
    }

    reply(scenario === "stale generation" ? 2 : 1);
    if (scenario === "stale generation") {
      expect(consumeQuestionEvent).not.toHaveBeenCalled();
      expect(scrollTargets).toEqual([]);
      await act(() => {
        publish({
          historyCheckpoint: { ...initial.historyCheckpoint!, generation: 2 },
        });
      });
      expect(locateQuestionEvent.mock.calls).toEqual([
        [7, ref, expect.any(String)],
        [7, ref, expect.any(String)],
      ]);
      expect(consumeQuestionEvent).not.toHaveBeenCalled();
      reply(2, 1);
    }
    if (windowStart) {
      expect(onExpandHistory).toHaveBeenCalledExactlyOnceWith(7, 16, 5);
      expect(consumeQuestionEvent).not.toHaveBeenCalled();
      expect(scrollTargets).toEqual([]);
      await act(() => {
        publish({
          historyRequests: [],
          historyWindowStart: 4,
          messages: [target],
          ...(scenario === "epoch reset"
            ? {
                messageIdEpoch: 1,
                historyCheckpoint: {
                  ...initial.historyCheckpoint!,
                  epoch: "second",
                },
              }
            : {}),
        });
      });
    } else {
      expect(onExpandHistory).not.toHaveBeenCalled();
    }
    if (scenario === "epoch reset") {
      expect(scrollTargets).toEqual([]);
      expect(consumeQuestionEvent).not.toHaveBeenCalled();
      return;
    }
    expect(scrollTargets).toEqual(
      scenario === "missing"
        ? []
        : [scenario === "view source" ? sourceRow : "delivery"],
    );
    expect(consumeQuestionEvent).toHaveBeenCalledExactlyOnceWith(7, ref);
  },
);

it.each(["revisit", "live echo", "expanded echo", "missing target"] as const)(
  "binds a question-event reply to its lookup across %s",
  async (scenario) => {
    const root = roots.create();
    const store = new TaskStore();
    const uuid = crypto.randomUUID();
    const ref = { qid: 42, event: "question_received" } as const;
    const query = "?qid=42&event=question_received";
    const delivery = {
      id: "delivery",
      type: "user" as const,
      seq: 4,
      content: [{ type: "text" as const, text: "May I proceed?" }],
    };
    const expanding = scenario === "expanded echo";
    const checkpoint = {
      epoch: "first",
      generation: 1,
      length: 20,
      window_start: expanding ? 10 : 0,
    };
    const state: Partial<TaskState> = {
      uuid,
      historyLoaded: true,
      historyLength: checkpoint.length,
      historyWindowStart: checkpoint.window_start,
      historyCheckpoint: checkpoint,
      messages: expanding
        ? []
        : [scenario === "missing target" ? { ...delivery, seq: 5 } : delivery],
    };
    const scrollTargets: (string | null)[] = [];
    const descriptor = Object.getOwnPropertyDescriptor(
      Element.prototype,
      "scrollIntoView",
    );
    Object.defineProperty(Element.prototype, "scrollIntoView", {
      configurable: true,
      value(this: Element) {
        scrollTargets.push(this.getAttribute("data-outline-key"));
      },
    });
    onTestFinished(() => {
      if (descriptor)
        Object.defineProperty(Element.prototype, "scrollIntoView", descriptor);
      else Reflect.deleteProperty(Element.prototype, "scrollIntoView");
    });
    const locateQuestionEvent = vi.fn<
      NonNullable<ComponentProps<typeof SessionView>["locateQuestionEvent"]>
    >(() => true);
    const consumeQuestionEvent = vi.fn();
    const publish = (update: Partial<TaskState>) => {
      store.publish([[uuid, { ...store.getTask(uuid)!, ...update }]], "always");
    };
    const onExpandHistory = vi.fn(() => {
      publish({ historyRequests: ["expand"] });
    });
    function renderJump(
      search: string,
      location?: ComponentProps<typeof SessionView>["questionEventLocation"],
    ) {
      roots.render(
        session(
          store.getTask(uuid) ?? state,
          false,
          undefined,
          undefined,
          undefined,
          {
            locateQuestionEvent,
            consumeQuestionEvent,
            onExpandHistory,
            questionEventSearch: search,
            questionEventLocation: location,
          },
          undefined,
          store,
        ),
        root,
      );
    }
    renderJump(query);
    const first = locateQuestionEvent.mock.calls[0]![2];
    const reply = {
      type: "question_event_location",
      tid: 7,
      event: ref,
      epoch: checkpoint.epoch,
      generation: checkpoint.generation,
      correlation_id: first,
      origin: 4,
      length: 20,
    } as const;

    if (scenario === "missing target") {
      expect(() => {
        renderJump(query, reply);
      }).toThrow("Missing question event target at origin 4");
      expect(locateQuestionEvent).toHaveBeenCalledOnce();
      expect(consumeQuestionEvent).not.toHaveBeenCalled();
      expect(scrollTargets).toEqual([]);
      return;
    }
    if (scenario === "revisit") {
      renderJump("");
      renderJump(query);
      renderJump(query, { ...reply, origin: null });
      renderJump(query, reply);
    } else {
      const publishEcho = () => {
        const windowStart = expanding ? 4 : 0;
        publish({
          messages: [{ ...delivery, id: "echo", seq: 20 }],
          historyRequests: [],
          historyWindowStart: windowStart,
          historyLength: 21,
          historyCheckpoint: {
            ...checkpoint,
            length: 21,
            window_start: windowStart,
          },
        });
      };
      if (expanding) {
        renderJump(query, reply);
        expect(onExpandHistory).toHaveBeenCalledExactlyOnceWith(7, 16, 5);
        await act(publishEcho);
      } else {
        await act(() => {
          // useSessionManager's flush publishes the batched task rows before Preact commits the reply.
          publishEcho();
          renderJump(query, reply);
        });
      }
    }
    expect(consumeQuestionEvent).not.toHaveBeenCalled();
    expect(scrollTargets).toEqual([]);
    expect(locateQuestionEvent).toHaveBeenCalledTimes(2);
    const second = locateQuestionEvent.mock.calls[1]![2];
    expect(second).not.toBe(first);
    renderJump(query, {
      ...reply,
      correlation_id: second,
      ...(scenario === "revisit" ? {} : { origin: 20, length: 21 }),
    });
    expect(scrollTargets).toEqual([
      scenario === "revisit" ? "delivery" : "echo",
    ]);
    expect(consumeQuestionEvent).toHaveBeenCalledExactlyOnceWith(7, ref);
  },
);
