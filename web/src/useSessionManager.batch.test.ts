import { taskListEntry } from "./testFixtures/controlMessages";
import { reduceTaskEvent } from "./taskFrames";
// @vitest-environment jsdom

import { TaskStoreContext } from "./useTaskStore";
import { expectSendWireOrder } from "./test-support/sendWireOrder";
import { loadingView } from "./historyReplayReset";
import { deliverFixtureEvent } from "./testing/isolatedEventFixtures";
import { PROTOCOL_FINGERPRINT } from "./generated/protocol";
import { OverlayProvider } from "./overlay";
import { testTaskCapabilities } from "./testFixtures/taskCapabilities";
import { h, render } from "preact";
import renderToString from "preact-render-to-string";
import { SessionView } from "./components/SessionView";
import { permissionAwaitingAgent } from "./permissionHandoff";
import { act } from "preact/test-utils";
import {
  afterEach,
  beforeAll,
  beforeEach,
  describe,
  expect,
  it,
  vi,
} from "vitest";
import { configureTreeSitterAssets } from "./lib/treeSitterRuntime";
import { installedTreeSitterBytes } from "./test-support/treeSitterAssets";
import { createDraftImageUploads } from "./draftImageUploads";
import type { Connection } from "./connection";
import type { HistoryBoundary, TaskListEntry } from "./protocol";
import { replaceHistoryBoundary } from "./sessionReducer";
import { sidebarRow } from "./taskProjections";
import { deepFreeze } from "./testing/deepFreeze";
import { replayStream, type ReplayOperation } from "./testing/replayStreams";
import type { TaskState } from "./types";
import {
  getLiveTaskForTest,
  useTaskManager,
  type TaskManager,
} from "./useSessionManager";
import { WriteBatch } from "./writeBatch";
import { withTaskLinks } from "./test-support/taskLinks";

beforeAll(() => {
  configureTreeSitterAssets(installedTreeSitterBytes);
});

const tid = 42;
let path: string;
const frames = new Map<number, FrameRequestCallback>();
const addToast = vi.fn();
let frameId = 0;
let root: Element;
let restoreDocumentHidden: () => void;
let manager: TaskManager;
let connection: InstanceType<typeof MockConnection>;

const browserDocument = vi.hoisted(() => {
  vi.stubGlobal("CSS", { supports: () => false });
  return { hidden: false };
});

vi.mock("preact-iso", () => ({
  useLocation: () => ({ route: vi.fn(), path }),
}));

vi.mock("./connection", () => ({
  Connection: function () {
    connection = new MockConnection();
    return connection;
  },
}));

vi.mock("./outbox", async (importOriginal) => {
  const actual = await importOriginal<typeof import("./outbox")>();
  return {
    ...actual,
    outbox: {
      ...actual.outbox,
      acceptSend: vi.fn(actual.outbox.acceptSend.bind(actual.outbox)),
    },
  };
});

// The hook assigns the callbacks when it connects.
const MockConnection = vi.hoisted(
  () =>
    class MockConnection {
      onTaskMessage!: NonNullable<Connection["onTaskMessage"]>;
      onUnconfirmedUserMessage!: NonNullable<
        Connection["onUnconfirmedUserMessage"]
      >;
      onControlMessage!: NonNullable<Connection["onControlMessage"]>;
      onStatusChange!: NonNullable<Connection["onStatusChange"]>;

      readonly requestTaskTypes = vi.fn<Connection["requestTaskTypes"]>();
      readonly sendMessage = vi.fn<Connection["sendMessage"]>(() => true);
      readonly saveDraft = vi.fn<Connection["saveDraft"]>();
      readonly sendAgentDialogResponse =
        vi.fn<Connection["sendAgentDialogResponse"]>();
      readonly sendAskUserResponse = vi.fn<Connection["sendAskUserResponse"]>();
      readonly sendPermissionPromptResponse =
        vi.fn<Connection["sendPermissionPromptResponse"]>();
      readonly unsendMessage = vi.fn<Connection["unsendMessage"]>();
      readonly resumeTask = vi.fn<Connection["resumeTask"]>(() => true);
      readonly requestHistory = vi.fn<Connection["requestHistory"]>(() => true);

      connect() {
        this.onStatusChange("connected");
      }

      disconnect() {
        this.onStatusChange("disconnected");
      }
    },
);

function Probe() {
  manager = useTaskManager(addToast);
  return null;
}

type ReplayEvent = Extract<ReplayOperation, { kind: "event" }>;

function deliver({ event, seq, ts, refs }: ReplayEvent) {
  deliverFixtureEvent(connection.onTaskMessage, tid, event, seq, ts, refs);
}

function deliverBoundaryPatch(
  boundary: HistoryBoundary | null,
  base: number,
  seq: number,
  ambiguous = false,
) {
  deliverFixtureEvent(
    connection.onTaskMessage,
    tid,
    {
      type: "cydo/boundary_patch",
      boundary,
      native_uuid_ambiguous: ambiguous,
    },
    seq,
    undefined,
    { base },
  );
}

function reduceEvent(task: TaskState, { event, seq, ts, refs }: ReplayEvent) {
  return reduceTaskEvent(task, event, seq, ts, refs);
}

function currentTask() {
  return manager.getByTid(tid)!;
}

async function flush(deliverMessages: () => void) {
  await act(() => {
    deliverMessages();
    expect(frames.size).toBe(1);
    const [id, callback] = frames.entries().next().value!;
    frames.delete(id);
    callback(0);
  });
  manager.store.forEachTask((task) => deepFreeze(task));
}

function listedTask(
  driver: TaskListEntry["driver"] = "claude",
  draft?: string,
): TaskListEntry {
  return taskListEntry({
    capabilities: testTaskCapabilities,
    tid,
    driver,
    runtime_driver: driver,
    draft,
    child_count: 0,
    browse_only: false,
    alive: true,
    resumable: false,
    input_state: "ready",
    agent_bound: false,
    isProcessing: true,
    status: "active",
  });
}

function publishTaskList(driver?: TaskListEntry["driver"], draft?: string) {
  return flush(() => {
    connection.onControlMessage({ type: "workspaces_list", workspaces: [] });
    connection.onControlMessage({
      type: "tasks_list",
      complete: true,
      tasks: [listedTask(driver, draft)],
    });
  });
}

function publishServerStatus(initialEvents: number) {
  return flush(() => {
    connection.onControlMessage({
      type: "server_status",
      protocol_fingerprint: PROTOCOL_FINGERPRINT,
      dev_mode: false,
      build_id: "",
      ui: {
        performance: {
          rendered_tasks: {
            target: 4,
            unrender_after_ms: 300_000,
            idle_delay_ms: 2_000,
          },
        },
        history: { initial_events: initialEvents },
        usage: { coloring: "pace", remaining: false },
        sidebar: { order: "oldest_first", sort: "creation" },
      },
      heic_conversion: { available: true },
      auth_enabled: false,
    });
  });
}

describe("task event batches", () => {
  beforeEach(async () => {
    path = "/source/project";
    vi.stubGlobal("location", { pathname: path });
    vi.stubGlobal("CSS", { supports: () => false });
    vi.stubGlobal(
      "IntersectionObserver",
      class {
        observe() {}
        disconnect() {}
      },
    );
    vi.stubGlobal("matchMedia", () => ({
      matches: true,
      addEventListener() {},
      removeEventListener() {},
    }));
    const documentHidden = vi
      .spyOn(document, "hidden", "get")
      .mockImplementation(() => browserDocument.hidden);
    restoreDocumentHidden = () => {
      documentHidden.mockRestore();
    };
    const session = new Map<string, string>();
    const local = new Map<string, string>();
    vi.stubGlobal("localStorage", {
      getItem: (key: string) => local.get(key) ?? null,
      setItem: (key: string, value: string) => local.set(key, value),
    });
    vi.stubGlobal("sessionStorage", {
      getItem: (key: string) => session.get(key) ?? null,
      setItem: (key: string, value: string) => session.set(key, value),
      removeItem: (key: string) => session.delete(key),
    });
    vi.stubGlobal("requestAnimationFrame", (callback: FrameRequestCallback) => {
      frames.set(++frameId, callback);
      return frameId;
    });
    vi.stubGlobal("cancelAnimationFrame", (id: number) => frames.delete(id));
    root = document.createElement("div");
    document.body.appendChild(root);

    await act(() => {
      render(h(Probe, {}), root);
    });
    await publishTaskList();
    expect(currentTask()).toBeDefined();
  });

  afterEach(async () => {
    await act(() => {
      render(null, root);
    });
    root.remove();
    frames.clear();
    restoreDocumentHidden();
    vi.unstubAllGlobals();
  });

  it("reports a correlated Resume error and waits for server task state", async () => {
    await flush(() => {
      connection.onControlMessage({
        type: "task_updated",
        task: taskListEntry({
          tid,
          child_count: 0,
          browse_only: false,
          alive: false,
          resumable: true,
          input_state: "stopped",
          agent_bound: true,
          isProcessing: false,
          status: "waiting",
        }),
      });
    });
    const task = currentTask();
    await act(() => {
      manager.resume(task.uuid);
    });
    expect(connection.resumeTask).toHaveBeenCalledExactlyOnceWith(
      tid,
      expect.any(String),
    );
    expect(currentTask()).toBe(task);
    const correlation_id = connection.resumeTask.mock.calls[0]![1];
    await act(() => {
      connection.onControlMessage({
        type: "task_write_result",
        tid,
        correlation_id,
        error: "Agent startup failed",
      });
    });
    expect(manager.serverError).toEqual({
      tid,
      message: "Agent startup failed",
    });
    expect(currentTask()).toBe(task);

    await flush(() => {
      connection.onControlMessage({
        type: "task_updated",
        task: taskListEntry({
          tid,
          child_count: 0,
          browse_only: false,
          alive: true,
          resumable: false,
          input_state: "ready",
          agent_bound: true,
          isProcessing: false,
          status: "alive",
        }),
      });
    });
    expect(currentTask()).toMatchObject({
      alive: true,
      resumable: false,
      status: "alive",
    });
  });

  describe("sidebar projection", () => {
    beforeEach(async () => {
      await flush(() => {
        connection.onControlMessage({
          type: "workspaces_list",
          workspaces: [
            {
              name: "source",
              projects: [
                { name: "project", path, virtual: false, exists: true },
              ],
              default_agent: "",
              default_task_type: "",
              discovery: "ready",
            },
          ],
        });
      });
    });

    const updateActivity = (last_active: number) =>
      flush(() => {
        connection.onControlMessage({
          type: "task_updated",
          task: taskListEntry({
            capabilities: testTaskCapabilities,
            tid,
            child_count: 0,
            browse_only: false,
            alive: true,
            resumable: false,
            input_state: "ready" as const,
            agent_bound: false,
            isProcessing: true,
            status: "active",
            workspace: "source",
            project_path: path,
            last_active,
          }),
        });
      });

    const setSort = (sort: "creation" | "activity") =>
      flush(() => {
        connection.onControlMessage({
          type: "server_status",
          protocol_fingerprint: PROTOCOL_FINGERPRINT,
          dev_mode: false,
          build_id: "",
          ui: {
            performance: {
              rendered_tasks: {
                target: 4,
                unrender_after_ms: 300_000,
                idle_delay_ms: 2_000,
              },
            },
            history: { initial_events: 1000 },
            usage: { coloring: "pace", remaining: false },
            sidebar: { order: "oldest_first", sort },
          },
          heic_conversion: { available: false },
          auth_enabled: false,
        });
      });

    it.each(["creation", "activity"] as const)(
      "tracks activity in the sidebar index with %s sorting",
      async (sort) => {
        await updateActivity(100);
        await setSort(sort);
        const before = manager.store.index("sidebar");
        expect([...before.values()]).toMatchObject([{ tid, lastActive: 100 }]);

        await updateActivity(200);
        const after = manager.store.index("sidebar");
        expect(after).not.toBe(before);
        expect([...after.values()]).toMatchObject([{ tid, lastActive: 200 }]);
      },
    );
  });

  it("keeps a newer AskUserQuestion pending when a stale response is sent", async () => {
    const prompt = {
      type: "ask_user_question" as const,
      tid,
      tool_use_id: "first",
      questions: [],
      draft: { answers: [], comment: "" },
    };
    await flush(() => {
      connection.onControlMessage(prompt);
      connection.onControlMessage({ ...prompt, tool_use_id: "second" });
    });
    const current = currentTask();
    expect(current.pendingAskUser?.toolUseId).toBe("second");

    const answer = JSON.stringify({ error: "Dismissed" });
    await act(() => {
      manager.sendAskUserResponse(tid, "first", answer);
    });

    expect(connection.sendAskUserResponse).toHaveBeenCalledExactlyOnceWith(
      tid,
      "first",
      answer,
    );
    expect(currentTask()).toBe(current);
  });

  it("waits for server status before requesting history with the configured budget", async () => {
    path = `/source/project/task/${tid}`;
    vi.stubGlobal("location", { pathname: path });
    await act(() => {
      render(h(Probe, {}), root);
    });
    expect(connection.requestHistory).not.toHaveBeenCalled();

    await publishServerStatus(50);
    expect(connection.requestHistory).toHaveBeenCalledExactlyOnceWith(
      tid,
      "",
      50,
      0,
    );
  });

  it("publishes once for 200 events and matches sequential reduction", async () => {
    const events: ReplayEvent[] = [];
    for (const operation of replayStream("claude", 42)) {
      if (operation.kind === "event") events.push(operation);
      if (events.length === 200) break;
    }
    const expected = events.reduce(reduceEvent, currentTask());
    const before = manager.store.version;
    await flush(() => {
      events.forEach(deliver);
    });

    expect(currentTask()).toEqual(expected);
    expect(manager.store.version - before).toBe(1);
  });

  it("applies later events, boundary replacements and acks after freezing each publication", async () => {
    const user = {
      kind: "event",
      event: {
        type: "item/started",
        item_type: "user_message",
        item_id: "history-user",
        content: [{ type: "text", text: "History prompt" }],
        history_boundary: { kind: "user", anchor: "original-anchor" },
      },
      seq: 1,
      ts: 1_700_000_000_001,
      refs: { base: null },
    } satisfies ReplayEvent;
    const nextUser = {
      ...user,
      event: { ...user.event, item_id: "next-user" },
      seq: 2,
      ts: user.ts + 1,
    } satisfies ReplayEvent;
    const nonce = "pending-user";
    await flush(() => {
      deliver(user);
      connection.onUnconfirmedUserMessage(
        tid,
        {
          type: "item/started",
          item_type: "user_message",
          item_id: nonce,
          content: [{ type: "text", text: "Pending prompt" }],
        },
        nonce,
        undefined,
        true,
        undefined,
        undefined,
        null,
      );
    });
    const before = currentTask();
    expect(before.messages).toContainEqual(
      expect.objectContaining({ nonce, ackState: 2 }),
    );

    const replacement = {
      ...user.event,
      history_boundary: { kind: "user", anchor: "new-anchor" },
    } as const;
    const deferred = {
      ...nextUser.event,
      history_boundary: { kind: "user", anchor: "next-anchor" },
    } as const;
    await flush(() => {
      deliver(nextUser);
      deliverBoundaryPatch(replacement.history_boundary, user.seq, 3);
      deliverBoundaryPatch(deferred.history_boundary, nextUser.seq, 4);
    });

    const updated = replaceHistoryBoundary(
      reduceEvent(before, nextUser),
      replacement,
      user.seq,
    );
    expect(currentTask()).toEqual(
      replaceHistoryBoundary(updated, deferred, nextUser.seq),
    );
    expect(currentTask().messages).toContainEqual(
      expect.objectContaining({ nonce, ackState: 2 }),
    );
  });

  it("withdraws a published prompt boundary through the connection", async () => {
    const user = {
      kind: "event",
      event: {
        type: "item/started",
        item_type: "user_message",
        item_id: "legacy-prompt",
        content: [{ type: "text", text: "Legacy prompt" }],
      },
      seq: 1,
      ts: 1_700_000_000_001,
      refs: { base: null },
    } satisfies ReplayEvent;
    const publication = {
      ...user.event,
      history_boundary: { kind: "user", anchor: "shared" },
    } as const;

    await flush(() => {
      deliver(user);
      deliverBoundaryPatch(publication.history_boundary, user.seq, 2);
    });
    expect(currentTask().replacementEvents.get(user.seq)).toEqual(publication);
    await flush(() => {
      deliverBoundaryPatch(null, user.seq, 3, true);
    });
    expect(currentTask().replacementEvents.get(user.seq)).toEqual({
      ...user.event,
      native_uuid_ambiguous: true,
    });
    expect(currentTask().messages).toHaveLength(1);
  });

  it("keeps a task deleted after an event in the same flush", async () => {
    const { uuid } = currentTask();
    await flush(() => {
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        {
          type: "item/started",
          item_type: "user_message",
          item_id: "before-control",
          content: [{ type: "text", text: "Before control message" }],
        },
        undefined,
        undefined,
        { base: null },
      );
      connection.onControlMessage({ type: "task_deleted", tid });
    });

    expect(manager.getByTid(tid)).toBeUndefined();
    expect(manager.store.getTask(uuid)).toBeUndefined();
  });

  it("keeps events on both sides of a title update in the same flush", async () => {
    await flush(() => {
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        {
          type: "item/started",
          item_type: "user_message",
          item_id: "before-control",
          content: [{ type: "text", text: "Before control message" }],
        },
        undefined,
        undefined,
        { base: null },
      );
      connection.onControlMessage({
        type: "title_update",
        tid,
        title: "Renamed",
      });
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        {
          type: "item/started",
          item_type: "user_message",
          item_id: "after-title",
          content: [{ type: "text", text: "After rename" }],
        },
        undefined,
        undefined,
        { base: null },
      );
    });

    expect(currentTask()).toMatchObject({
      title: "Renamed",
      messages: [
        {
          type: "user",
          content: [{ type: "text", text: "Before control message" }],
        },
        { type: "user", content: [{ type: "text", text: "After rename" }] },
      ],
    });
  });

  const replayEvents: ReplayEvent[] = [];
  for (const operation of replayStream("claude", 42)) {
    if (operation.kind === "event") replayEvents.push(operation);
    if (replayEvents.length === 100) break;
  }

  async function requestInitialHistory(initialEvents?: number) {
    const previousPath = path;
    path = `/source/project/task/${tid}`;
    vi.stubGlobal("location", { pathname: path });
    await act(() => {
      render(h(Probe, {}), root);
    });
    if (initialEvents !== undefined) await publishServerStatus(initialEvents);
    path = previousPath;
    vi.stubGlobal("location", { pathname: path });
    await act(() => {
      render(h(Probe, {}), root);
    });
    expect(currentTask().historyRequests).toEqual(["replace"]);
  }

  function startHistory(total = replayEvents.length) {
    connection.onControlMessage({
      type: "task_history_start",
      outline: [],
      tid,
      total,
      window_start: 0,
      history_length: total,
      user_before_window: false,
      epoch: "test-epoch",
      generation: 1,
    });
  }

  function endHistory() {
    connection.onControlMessage({ type: "task_history_end", tid });
  }

  async function completeInitialHistory() {
    await requestInitialHistory(3);
    await flush(() => {
      startHistory(0);
      endHistory();
    });
  }

  it.each([false, true])(
    "writes when outbox storage fails and recovers on rejection (%s)",
    async (rejected) => {
      await requestInitialHistory(3);
      const setItem = localStorage.setItem.bind(localStorage);
      const write = vi
        .spyOn(localStorage, "setItem")
        .mockImplementation((key, value) => {
          if (key === "cydo.outbox.v1") {
            throw new DOMException(
              "Outbox quota exceeded",
              "QuotaExceededError",
            );
          }
          setItem(key, value);
        });
      try {
        await act(() => {
          manager.send(currentTask().uuid, "Send despite storage failure");
        });
        expect(write).toHaveBeenCalledWith(
          "cydo.outbox.v1",
          expect.any(String),
        );
        expect(localStorage.getItem("cydo.outbox.v1")).toBeNull();
        expect(connection.sendMessage).toHaveBeenCalledTimes(1);

        const nonce = connection.sendMessage.mock.calls[0]![2];
        if (rejected) {
          await act(() => {
            connection.onControlMessage({
              type: "error",
              tid,
              operation: "request_history",
              message: "History unavailable",
            });
            connection.onControlMessage({
              type: "cydo/submission_rejected",
              tid,
              kind: "validation",
              correlation_id: nonce,
              reason: "Request task history before sending a message",
            });
          });
          expect(currentTask().messages).toEqual([]);
          expect(currentTask().recoveredDrafts.map(({ text }) => text)).toEqual(
            ["Send despite storage failure"],
          );
        } else {
          await flush(() => {
            startHistory(0);
            endHistory();
          });
        }
        expect(connection.sendMessage.mock.calls).toEqual([
          [
            tid,
            [{ type: "text", text: "Send despite storage failure" }],
            expect.any(String),
          ],
        ]);
        expectSendWireOrder(connection, new Map([[tid, [nonce]]]));
      } finally {
        write.mockRestore();
      }
    },
  );

  it("ignores deleted history replies while the next selected task loads", async () => {
    const survivorTid = tid + 1;
    const user = {
      type: "item/started",
      item_type: "user_message",
      item_id: "replayed-user",
      uuid: "replayed-user",
      content: [{ type: "text", text: "Replayed user prompt" }],
    } satisfies ReplayEvent["event"];
    path = `/source/project/task/${tid}`;
    vi.stubGlobal("location", { pathname: path });
    await act(() => {
      render(h(Probe, {}), root);
    });
    await publishServerStatus(3);
    await flush(() => {
      connection.onControlMessage({ type: "task_reload", tid, reason: "exit" });
    });
    expect(connection.requestHistory.mock.calls.map(([id]) => id)).toEqual([
      tid,
      tid,
    ]);
    await flush(() => {
      connection.onControlMessage({
        type: "task_updated",
        task: taskListEntry({
          capabilities: testTaskCapabilities,
          tid: survivorTid,
          child_count: 0,
          browse_only: false,
          alive: true,
          resumable: false,
          input_state: "ready" as const,
          agent_bound: false,
          isProcessing: false,
          status: "active",
        }),
      });
      startHistory(1);
    });
    await flush(() => {
      connection.onControlMessage({ type: "task_deleted", tid });
    });

    path = `/source/project/task/${survivorTid}`;
    vi.stubGlobal("location", { pathname: path });
    await act(() => {
      render(h(Probe, {}), root);
    });
    expect(connection.requestHistory.mock.lastCall?.[0]).toBe(survivorTid);
    const survivor = manager.getByTid(survivorTid);
    expect(survivor?.historyRequests).toEqual(["replace"]);
    await flush(() => {
      deliverFixtureEvent(connection.onTaskMessage, tid, user, 0, undefined, {
        base: null,
      });
      endHistory();
      connection.onControlMessage({
        type: "error",
        tid,
        operation: "request_history",
        message: "Task history is unavailable",
      });
    });
    expect(manager.getByTid(tid)).toBeUndefined();
    expect(manager.getByTid(survivorTid)).toEqual(survivor);
    expect(manager.serverError).toBeNull();

    await flush(() => {
      connection.onControlMessage({
        type: "task_history_start",
        outline: [],
        tid: survivorTid,
        total: 1,
        window_start: 0,
        history_length: 1,
        user_before_window: false,
        epoch: "test-epoch",
        generation: 1,
      });
      deliverFixtureEvent(
        connection.onTaskMessage,
        survivorTid,
        user,
        0,
        undefined,
        { base: null },
      );
      connection.onControlMessage({
        type: "task_history_end",
        tid: survivorTid,
      });
    });
    expect(manager.getByTid(survivorTid)).toMatchObject({
      historyLoaded: true,
      messages: [{ uuid: user.uuid }],
    });
  });

  const historyUser = (uuid: string) =>
    ({
      type: "item/started",
      item_type: "user_message",
      item_id: uuid,
      uuid,
      content: [{ type: "text", text: uuid }],
    }) satisfies ReplayEvent["event"];

  function startWindow(windowStart: number, total: number, historyLength = 12) {
    connection.onControlMessage({
      type: "task_history_start",
      outline: [],
      tid,
      total,
      window_start: windowStart,
      history_length: historyLength,
      user_before_window: windowStart > 0,
      epoch: "test-epoch",
      generation: 1,
    });
  }

  async function publishWindow(historyLength = 12) {
    await flush(() => {
      startWindow(9, 1, historyLength);
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        historyUser("recent"),
        9,
        undefined,
        { base: null },
      );
      endHistory();
    });
  }

  it("verifier keeps an omitted live acknowledgement out of the window while settling the outbox", async () => {
    await requestInitialHistory(3);
    await publishWindow(10);
    const { outbox } = await import("./outbox");
    const accept = vi.spyOn(outbox, "acceptSend");
    await flush(() => {
      connection.onUnconfirmedUserMessage(
        tid,
        historyUser("visible-receipt"),
        "receipt-in-window",
        undefined,
        true,
        10,
        undefined,
        null,
      );
    });
    expect(currentTask().messages.at(-1)).toMatchObject({
      ackState: 2,
      nonce: "receipt-in-window",
    });
    const before = currentTask().messages;
    await flush(() => {
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        historyUser("omitted-event"),
        7,
        undefined,
        { base: null },
      );
    });
    expect(currentTask().messages).toEqual(before);
    accept.mockClear();
    await flush(() => {
      connection.onUnconfirmedUserMessage(
        tid,
        historyUser("omitted-receipt"),
        "receipt-under-window",
        undefined,
        true,
        8,
        undefined,
        null,
      );
      expect(accept.mock.calls).toEqual([[tid, "receipt-under-window"]]);
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        historyUser("after-omitted-receipt"),
        11,
        undefined,
        { base: null },
      );
    });
    expect(currentTask().messages.slice(0, -1)).toEqual(before);
    expect(currentTask().messages.at(-1)?.uuid).toBe("after-omitted-receipt");
  });

  it("removes an optimistic row whose receipt precedes the window", async () => {
    await requestInitialHistory(3);
    await publishWindow(11);
    await act(() => {
      manager.send(currentTask().uuid, "Held prompt");
    });
    const held = currentTask().messages.at(-1)!;
    const { outbox } = await import("./outbox");
    const accept = vi.spyOn(outbox, "acceptSend");
    expect(held.ackState).toBe(4);
    expect(typeof held.nonce).toBe("string");
    await flush(() => {
      connection.onUnconfirmedUserMessage(
        tid,
        historyUser("accepted"),
        held.nonce,
        undefined,
        true,
        8,
        undefined,
        null,
      );
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        historyUser("next"),
        11,
        undefined,
        { base: null },
      );
    });
    expect(accept).toHaveBeenCalledWith(tid, held.nonce);
    expect(currentTask().messages).toMatchObject([
      { uuid: "recent" },
      { uuid: "next" },
    ]);
  });

  it.each(["echo", "cancel"] as const)(
    "verifier converges after an omitted receipt followed by live %s",
    async (outcome) => {
      await requestInitialHistory(3);
      await publishWindow(12);
      await act(() => {
        manager.send(currentTask().uuid, "Held prompt");
      });
      const held = currentTask().messages.at(-1)!;
      const { outbox } = await import("./outbox");
      const accept = vi.spyOn(outbox, "acceptSend");
      await flush(() => {
        connection.onUnconfirmedUserMessage(
          tid,
          { ...historyUser("Held prompt"), pending: true },
          held.nonce,
          held.nonce,
          false,
          8,
          held.nonce,
          null,
        );
      });
      expect(accept).toHaveBeenCalledWith(tid, held.nonce);
      expect(currentTask().messages.map((row) => row.uuid)).toEqual(["recent"]);
      await flush(() => {
        connection.onTaskMessage(
          tid,
          outcome === "echo"
            ? {
                ...historyUser(held.nonce!),
                is_replay: true,
                browser_nonce: held.nonce,
                correlation_id: held.nonce,
              }
            : {
                type: "user_message/consumed",
                uuid: held.nonce!,
                correlation_id: held.nonce,
                consumed_as: "cancelled",
              },
          12,
          12,
          { base: 8 },
        );
      });
      expect(currentTask().messages.map((row) => row.uuid)).toEqual(
        outcome === "echo" ? ["recent", held.nonce] : ["recent"],
      );
    },
  );

  it.each(["omitted", "duplicate", "matched receipt"] as const)(
    "matches a replayed observer echo after %s settlement",
    async (disposition) => {
      await requestInitialHistory(3);
      await act(() => {
        manager.send(currentTask().uuid, "Held prompt");
      });
      const nonce = currentTask().messages.at(-1)!.nonce!;
      await flush(() => {
        startWindow(9, 2, 13);
        deliverFixtureEvent(
          connection.onTaskMessage,
          tid,
          historyUser("recent"),
          9,
          undefined,
          { base: null },
        );
        connection.onTaskMessage(
          tid,
          {
            ...historyUser("native-echo"),
            is_replay: true,
            correlation_id: nonce,
          },
          12,
          12,
          { base: disposition === "omitted" ? 8 : null },
        );
        endHistory();
      });
      const observerRows = currentTask().messages.filter(
        (row) => row.ackState !== 4,
      );
      expect(loadingView(currentTask()).optimistic).toEqual([nonce]);
      expect(observerRows.map((row) => row.uuid)).toEqual([
        "recent",
        "native-echo",
      ]);
      if (disposition === "duplicate") {
        await act(() => {
          connection.onControlMessage({
            type: "cydo/submission_duplicate",
            tid,
            browser_nonce: nonce,
            correlation_id: nonce,
          });
        });
      } else {
        const omitted = disposition === "omitted";
        await flush(() => {
          connection.onUnconfirmedUserMessage(
            tid,
            historyUser("receipt"),
            nonce,
            undefined,
            true,
            omitted ? 8 : 13,
            nonce,
            omitted ? null : 12,
          );
        });
      }
      expect(currentTask().messages).toEqual(observerRows);
    },
  );

  it("settles and renders only the matching prompt on a browser-stamped echo", async () => {
    await requestInitialHistory(3);
    await publishWindow(10);
    const prompt = "UniquePendingPromptForConfirmation";
    await act(() => {
      manager.send(currentTask().uuid, "first pending");
      manager.send(currentTask().uuid, prompt);
    });
    const [first, second] = currentTask().messages.filter(
      (row) => row.ackState === 4,
    );
    const { outbox } = await import("./outbox");
    let pending = [
      { tid, nonce: first!.nonce!, content: "first pending", createdAt: 1 },
      { tid, nonce: second!.nonce!, content: prompt, createdAt: 2 },
    ];
    const entries = vi.spyOn(outbox, "byTid").mockImplementation(() => pending);
    const accept = vi
      .spyOn(outbox, "acceptSend")
      .mockClear()
      .mockImplementation((_tid, nonce) => {
        pending = pending.filter((entry) => entry.nonce !== nonce);
      });
    try {
      expect(renderSession().split(prompt)).toHaveLength(2);
      await flush(() => {
        connection.onTaskMessage(
          tid,
          {
            ...historyUser("native-echo"),
            browser_nonce: second!.nonce,
            content: [{ type: "text", text: prompt }],
          },
          10,
          10,
          { base: null },
        );
      });
      expect(
        currentTask().messages.filter((row) => row.ackState === 4),
      ).toEqual([first]);
      expect(
        currentTask().messages.filter((row) => row.originSeq === 10),
      ).toHaveLength(1);
      expect(accept).toHaveBeenCalledExactlyOnceWith(tid, second!.nonce);
      expect(renderSession().split(prompt)).toHaveLength(2);
    } finally {
      entries.mockRestore();
      accept.mockReset();
    }
  });

  it("keeps two pending sends after stored rows in an intermediate replay publication", async () => {
    await requestInitialHistory(3);
    await act(() => {
      manager.send(currentTask().uuid, "First pending");
      manager.send(currentTask().uuid, "Second pending");
      manager.send(currentTask().uuid, "Settled during replay");
    });
    const pending = currentTask().messages.slice(0, 2);
    const settled = currentTask().messages[2]!.nonce!;
    await flush(() => {
      startWindow(9, 3);
    });
    await flush(() => {
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        historyUser("older"),
        9,
        undefined,
        { base: null },
      );
      connection.onUnconfirmedUserMessage(
        tid,
        historyUser("unrelated"),
        settled,
        undefined,
        false,
        10,
        settled,
        null,
      );
    });
    expect(currentTask().historyLoaded).toBe(false);
    expect(currentTask().messages.map((row) => row.originSeq)).toEqual([
      9,
      10,
      undefined,
      undefined,
    ]);
    expect(currentTask().messages.slice(-2)).toEqual(pending);
    await flush(() => {
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        historyUser("newer"),
        11,
        undefined,
        { base: null },
      );
      endHistory();
    });
    expect(currentTask().messages.map((row) => row.originSeq)).toEqual([
      9,
      10,
      11,
      undefined,
      undefined,
    ]);
    expect(currentTask().messages.slice(-2)).toEqual(pending);
  });

  it("creates a stored row when a creating receipt follows duplicate settlement", async () => {
    await requestInitialHistory(3);
    await publishWindow(10);
    await act(() => {
      manager.send(currentTask().uuid, "Held prompt");
    });
    const nonce = currentTask().messages.at(-1)!.nonce!;
    await act(() => {
      connection.onControlMessage({
        type: "cydo/submission_duplicate",
        tid,
        browser_nonce: nonce,
        correlation_id: nonce,
      });
    });
    expect(currentTask().messages.map((row) => row.uuid)).toEqual(["recent"]);
    await flush(() => {
      connection.onUnconfirmedUserMessage(
        tid,
        historyUser("receipt"),
        nonce,
        undefined,
        false,
        10,
        nonce,
        null,
      );
    });
    expect(currentTask().messages).toMatchObject([
      { uuid: "recent" },
      { nonce, originSeq: 10, ackState: 3 },
    ]);
  });

  describe.each([false, true])(
    "mounted replay reset (agent acked=%s)",
    (acked) => {
      it.each(["replay receipt", "live receipt", "confirmation only"] as const)(
        "keeps stored rows in observer order with %s",
        async (settlement) => {
          const { outbox } = await import("./outbox");
          const accept = vi.spyOn(outbox, "acceptSend");
          accept.mockClear();
          const receipt = {
            ...historyUser("receipt"),
            pending: true,
            content: [{ type: "text" as const, text: "Server-framed content" }],
            meta: {
              label: "Session start",
              bodyVar: "task_description",
              vars: { task_description: "Server-framed content" },
            },
          };

          async function prepare() {
            await requestInitialHistory(3);
            await publishWindow();
            path = `/source/project/task/${tid}`;
            vi.stubGlobal("location", { pathname: path });
            await act(() => {
              render(h(Probe, {}), root);
            });
          }

          await prepare();
          await act(() => {
            manager.send(currentTask().uuid, "Optimistic text");
          });
          const held = currentTask().messages.at(-1)!;
          expect(held).toMatchObject({ ackState: 4 });
          const nonce = held.nonce!;
          const receiveReceipt = () => {
            connection.onUnconfirmedUserMessage(
              tid,
              receipt,
              nonce,
              "native",
              acked,
              10,
              nonce,
              null,
            );
          };

          async function replay(initiator: boolean) {
            const snapshots = [];
            const snapshot = () =>
              getLiveTaskForTest!(tid)!
                .messages.filter(
                  (row) => row.type === "user" && row.ackState !== 4,
                )
                .map(({ id: _id, ...row }) => row);
            const replayReceipt = settlement === "replay receipt";
            await flush(() => {
              connection.onControlMessage({
                type: "task_reload",
                tid,
                reason: "edit",
              });
            });
            snapshots.push(snapshot());
            await flush(() => {
              const rows = replayReceipt ? 2 : 1;
              startWindow(9, rows, 9 + rows);
            });
            snapshots.push(snapshot());
            await flush(() => {
              deliverFixtureEvent(
                connection.onTaskMessage,
                tid,
                historyUser("older"),
                9,
                undefined,
                { base: null },
              );
            });
            snapshots.push(snapshot());
            expectLoadingView(1);
            if (initiator) expect(accept).not.toHaveBeenCalled();
            if (replayReceipt) {
              await flush(receiveReceipt);
              if (initiator)
                expect(accept).toHaveBeenCalledExactlyOnceWith(tid, nonce);
              snapshots.push(snapshot());
              expectLoadingView(2);
            }
            await flush(endHistory);
            snapshots.push(snapshot());
            expect(snapshot().map((row) => row.originSeq)).toEqual(
              replayReceipt ? [9, 10] : [9],
            );
            if (initiator && !replayReceipt) {
              expect(currentTask().messages.at(-1)).toEqual(held);
              expect(accept).not.toHaveBeenCalled();
            }
            if (settlement === "live receipt") {
              await flush(receiveReceipt);
            } else if (settlement === "confirmation only") {
              await flush(() => {
                connection.onTaskMessage(
                  tid,
                  { ...historyUser("confirmed"), browser_nonce: nonce },
                  10,
                  10,
                  { base: null },
                );
              });
            }
            if (settlement !== "confirmation only") {
              expect(currentTask().messages.at(-1)).toMatchObject({
                content: receipt.content,
                cydoMeta: receipt.meta,
                ackState: acked ? 2 : 3,
              });
              if (initiator)
                expect(accept).toHaveBeenCalledExactlyOnceWith(tid, nonce);
            }
            expect(currentTask().messages.map((row) => row.originSeq)).toEqual([
              9, 10,
            ]);
            if (initiator) {
              const expectedId =
                settlement === "confirmation only" ? "user-echo-1-10" : held.id;
              expect(currentTask().messages[1]?.id).toBe(expectedId);
            }
            return {
              snapshots,
              rows: currentTask().messages.map(({ id: _id, ...row }) => row),
            };
          }

          try {
            const initiating = await replay(true);
            await act(() => {
              render(null, root);
            });
            await act(() => {
              render(h(Probe, {}), root);
            });
            await publishTaskList();
            await prepare();
            expect(await replay(false)).toEqual(initiating);
          } finally {
            accept.mockRestore();
          }
        },
      );
    },
  );

  it("counts a persisted agent-acked envelope during initial replay", async () => {
    await requestInitialHistory(3);
    await flush(() => {
      startWindow(9, 3);
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        historyUser("persisted"),
        9,
        undefined,
        { base: null },
      );
    });
    expect(currentTask().historyReceived).toBe(1);
    await flush(() => {
      connection.onUnconfirmedUserMessage(
        tid,
        historyUser("acked"),
        "acked-nonce",
        undefined,
        true,
        undefined,
        undefined,
        null,
      );
    });
    expect(currentTask().historyReceived).toBe(2);
    await flush(endHistory);
    expect(currentTask().messages.at(-1)).toMatchObject({ ackState: 2 });
  });

  it("settles a cancelled Copilot receipt live and after tab reload with one server draft", async () => {
    const prompt = "Recover this Copilot prompt";
    await flush(() => {
      connection.onControlMessage({
        type: "task_updated",
        task: listedTask("copilot"),
      });
    });
    await completeInitialHistory();
    await act(() => {
      manager.send(currentTask().uuid, prompt);
    });
    const nonce = connection.sendMessage.mock.lastCall![2];
    const accept = () => {
      connection.onUnconfirmedUserMessage(
        tid,
        { ...historyUser(nonce), content: [{ type: "text", text: prompt }] },
        nonce,
        undefined,
        true,
        0,
        nonce,
        null,
      );
    };
    const cancel = () => {
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        {
          type: "user_message/consumed",
          uuid: nonce,
          correlation_id: nonce,
          consumed_as: "cancelled",
        },
        1,
        undefined,
        { base: 0 },
      );
    };
    const expectSettled = () => {
      expect(currentTask()).toMatchObject({
        driver: "copilot",
        historyLoaded: true,
        messages: [],
        serverDraft: prompt,
        recoveredDrafts: [],
      });
    };

    await flush(accept);
    expect(currentTask().messages).toEqual([
      expect.objectContaining({ ackState: 2, nonce }),
    ]);
    await flush(() => {
      connection.onControlMessage({
        type: "draft_updated",
        tid,
        rev: 1,
        op: "set",
        text: prompt,
      });
    });
    expect(currentTask().serverDraft).toBe(prompt);
    await flush(cancel);
    expectSettled();

    await act(() => {
      render(null, root);
    });
    await act(() => {
      render(h(Probe, {}), root);
    });
    await publishTaskList("copilot", prompt);
    await requestInitialHistory(3);
    await flush(() => {
      startHistory(2);
      accept();
      cancel();
      endHistory();
    });
    expectSettled();
  });

  it("requests twice the visible history span, then requests the entire history", async () => {
    await requestInitialHistory(3);
    await publishWindow();
    await act(() => {
      manager.loadMoreHistory(tid);
    });
    expect(connection.requestHistory).toHaveBeenLastCalledWith(tid, "", 6, 9);

    await flush(() => {
      startWindow(6, 2);
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        historyUser("earlier"),
        6,
        undefined,
        { base: null },
      );
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        historyUser("recent"),
        9,
        undefined,
        { base: null },
      );
      endHistory();
    });
    await act(() => {
      manager.loadAllHistory(tid);
    });
    expect(connection.requestHistory).toHaveBeenLastCalledWith(tid, "", 0, 0);
  });

  it("publishes ordinary draft presence while keeping partial expansion history hidden", async () => {
    await requestInitialHistory(3);
    await publishWindow();
    const { uuid, messages } = currentTask();
    const drafts = manager.ordinaryDraftStore;
    drafts.ensure(uuid, "");
    await act(() => {
      manager.loadMoreHistory(tid);
    });
    await flush(() => {
      startWindow(6, 2);
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        historyUser("earlier"),
        6,
        undefined,
        { base: null },
      );
    });

    const hasOrdinaryDraft = () =>
      manager.store.projectTid(tid, sidebarRow)?.hasOrdinaryDraft;
    expect(hasOrdinaryDraft()).toBe(false);
    for (const [draft, present] of [
      ["Draft during history expansion", true],
      ["", false],
    ] as const) {
      await act(() => {
        drafts.write(uuid, draft);
      });
      expect(hasOrdinaryDraft()).toBe(present);
      expect(currentTask()).toMatchObject({
        historyRequests: ["expand"],
        historyReceived: 1,
      });
      expect(currentTask().messages).toBe(messages);
    }

    await flush(() => {
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        historyUser("recent"),
        9,
        undefined,
        { base: null },
      );
      endHistory();
    });
    expect(currentTask().messages.map((message) => message.uuid)).toEqual([
      "earlier",
      "recent",
    ]);
    expect(hasOrdinaryDraft()).toBe(false);
  });

  it("publishes the server fallback during expansion when no composer owns the draft", async () => {
    await requestInitialHistory(3);
    await publishWindow();
    const { uuid, messages } = currentTask();
    expect(manager.ordinaryDraftStore.read(uuid)).toBeUndefined();
    await act(() => {
      manager.loadMoreHistory(tid);
    });
    await flush(() => {
      startWindow(6, 2);
    });
    const present = () =>
      manager.store.projectTid(tid, sidebarRow)?.hasOrdinaryDraft;
    expect(present()).toBe(false);
    await flush(() => {
      connection.onControlMessage({
        type: "task_updated",
        task: taskListEntry({
          capabilities: testTaskCapabilities,
          tid,
          child_count: 0,
          alive: true,
          resumable: false,
          browse_only: false,
          input_state: "ready" as const,
          agent_bound: false,
          isProcessing: false,
          status: "active",
          draft: "server fallback",
        }),
      });
    });
    expect(currentTask().messages).toBe(messages);
    expect(manager.ordinaryDraftStore.read(uuid)).toBeUndefined();
    expect(present()).toBe(true);
    await flush(() => {
      connection.onControlMessage({
        type: "task_updated",
        task: taskListEntry({
          capabilities: testTaskCapabilities,
          tid,
          child_count: 0,
          alive: false,
          resumable: false,
          browse_only: false,
          input_state: "stopped" as const,
          agent_bound: false,
          isProcessing: false,
          status: "pending",
          draft: "server fallback",
        }),
      });
    });
    expect(currentTask().messages).toBe(messages);
    expect(present()).toBe(false);

    await flush(() => {
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        historyUser("earlier"),
        6,
        undefined,
        { base: null },
      );
    });
    expect(currentTask().messages).toBe(messages);
    expect(present()).toBe(true);

    await flush(() => {
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        historyUser("recent"),
        9,
        undefined,
        { base: null },
      );
      endHistory();
    });
    expect(currentTask().publishedReplay).toBeUndefined();
    expect(present()).toBe(true);
  });

  it("publishes expansion progress while keeping the old messages until replay ends", async () => {
    await requestInitialHistory(3);
    await publishWindow();
    const oldMessages = currentTask().messages;
    await act(() => {
      manager.loadMoreHistory(tid);
    });

    const expectProgress = (received: number) => {
      expect
        .soft(currentTask(), `after ${received} replayed events`)
        .toMatchObject({
          historyLoaded: true,
          historyRequests: ["expand"],
          historyTotal: 2,
          historyReceived: received,
          messages: oldMessages,
        });
    };

    await flush(() => {
      startWindow(6, 2);
    });
    expectProgress(0);
    await flush(() => {
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        historyUser("earlier"),
        6,
        undefined,
        { base: null },
      );
    });
    expectProgress(1);
    await flush(() => {
      connection.onUnconfirmedUserMessage(
        tid,
        historyUser("queued"),
        "queued",
        undefined,
        undefined,
        undefined,
        undefined,
        null,
      );
    });
    expectProgress(2);
    const operations = { fork: { user: "jsonl" as const }, undo: {} };
    await flush(() => {
      connection.onControlMessage({
        type: "history_operations",
        tid,
        history_operations: operations,
      });
    });
    expectProgress(2);

    await flush(endHistory);
    expect(currentTask()).toMatchObject({
      historyLoaded: true,
      historyRequests: [],
      historyReceived: undefined,
      historyTotal: undefined,
      historyOperations: operations,
      messages: [{ uuid: "earlier" }, { nonce: "queued", ackState: 3 }],
    });
  });

  it("reuses the expanded budget on reload and waits for fresh status on reconnect", async () => {
    path = `/source/project/task/${tid}`;
    vi.stubGlobal("location", { pathname: path });
    await act(() => {
      render(h(Probe, {}), root);
    });
    await publishServerStatus(3);
    await publishWindow();
    await act(() => {
      manager.loadMoreHistory(tid);
    });
    await flush(() => {
      startWindow(6, 1);
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        historyUser("recent"),
        9,
        undefined,
        { base: null },
      );
      endHistory();
    });
    connection.requestHistory.mockClear();
    await flush(() => {
      connection.onControlMessage({ type: "task_reload", tid, reason: "edit" });
    });
    expect(connection.requestHistory).toHaveBeenCalledExactlyOnceWith(
      tid,
      "",
      6,
      0,
    );

    connection.requestHistory.mockClear();
    await act(() => {
      connection.disconnect();
    });
    await act(() => {
      connection.connect();
    });
    await publishTaskList();
    expect(connection.requestHistory).not.toHaveBeenCalled();

    await publishServerStatus(4);
    expect(connection.requestHistory).toHaveBeenCalledExactlyOnceWith(
      tid,
      "",
      4,
      0,
    );
  });

  it("applies an inactive reload bundle before the next subscribed live delta", async () => {
    await requestInitialHistory(3);
    await publishWindow();
    await flush(() => {
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        { ...historyUser("not-persisted"), pending: true },
        12,
      );
    });
    await act(() => {
      manager.loadAllHistory(tid);
    });
    await flush(() => {
      connection.onControlMessage({
        type: "task_reload",
        tid,
        reason: "continuation",
      });
    });
    expect(connection.requestHistory).toHaveBeenLastCalledWith(tid, "", 0, 0);

    await flush(() => {
      startWindow(0, 2, 2);
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        historyUser("recent"),
        0,
        undefined,
        { base: null },
      );
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        {
          type: "item/started",
          item_type: "text",
          item_id: "subscribed-assistant",
          text: "Before",
        },
        1,
        undefined,
        { rowBase: 1 },
      );
      endHistory();
    });
    await flush(() => {
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        {
          type: "item/delta",
          delta_type: "text_delta",
          item_id: "subscribed-assistant",
          content: " and after",
        },
        2,
        undefined,
        { base: 1 },
      );
    });
    const task = currentTask();
    expect(task).toMatchObject({
      historyLoaded: true,
      historyWindowStart: 0,
      recoveredDrafts: [{ seq: 1, text: "not-persisted" }],
      recoveredDraftSeq: 1,
    });
    expect(
      task.blocks.get(task.itemIdMap.get("subscribed-assistant")!),
    ).toMatchObject({
      text: "Before and after",
    });
  });

  it("renders an import preview after a rejected preview on the same socket", async () => {
    async function route(workspace: string) {
      path = `/${workspace}/project/task/${tid}`;
      vi.stubGlobal("location", { pathname: path });
      await act(() => {
        render(h(Probe, {}), root);
      });
    }
    await flush(() => {
      connection.onControlMessage({
        type: "task_updated",
        task: taskListEntry({
          capabilities: testTaskCapabilities,
          tid,
          child_count: 0,
          browse_only: false,
          alive: false,
          isProcessing: false,
          resumable: true,
          input_state: "stopped" as const,
          agent_bound: true,
          status: "importable",
          import_workspaces: ["local"],
        }),
      });
    });
    await route("other");
    await publishServerStatus(3);
    const socket = connection;
    expect(socket.requestHistory).toHaveBeenLastCalledWith(tid, "other", 3, 0);
    await flush(() => {
      socket.onControlMessage({
        type: "error",
        tid,
        operation: "request_history",
        message: "Incompatible preview workspace",
      });
    });
    expect(manager.serverError).toMatchObject({
      tid,
      message: "Incompatible preview workspace",
    });

    await route("local");
    expect(connection).toBe(socket);
    expect(socket.requestHistory).toHaveBeenLastCalledWith(tid, "local", 3, 0);
    await flush(() => {
      startWindow(9, 1);
      deliverFixtureEvent(
        socket.onTaskMessage,
        tid,
        historyUser("valid preview"),
        9,
        undefined,
        { base: null },
      );
      endHistory();
    });
    expect(currentTask()).toMatchObject({
      historyLoaded: true,
      historyWindowStart: 9,
      messages: [{ uuid: "valid preview" }],
    });
    await act(() => {
      manager.loadAllHistory(tid);
    });
    expect(currentTask().historyRequests).toEqual(["expand"]);
    await flush(() => {
      socket.onControlMessage({
        type: "error",
        tid,
        message: "Unrelated error",
      });
    });
    expect(currentTask().historyRequests).toEqual(["expand"]);
    await flush(() => {
      socket.onControlMessage({
        type: "error",
        tid,
        operation: "request_history",
        message: "Preview no longer available",
      });
    });
    expect(manager.serverError?.message).toBe("Preview no longer available");
    expect(currentTask()).toMatchObject({
      historyLoaded: true,
      historyWindowStart: 9,
      historyRequests: [],
    });
    await act(() => {
      manager.loadAllHistory(tid);
    });
    expect(currentTask().historyRequests).toEqual(["expand"]);
  });

  it("reopens an import preview with its widened span in another workspace", async () => {
    async function route(workspace: string) {
      path = `/${workspace}/project/task/${tid}`;
      vi.stubGlobal("location", { pathname: path });
      await act(() => {
        render(h(Probe, {}), root);
      });
    }

    await flush(() => {
      connection.onControlMessage({
        type: "task_updated",
        task: taskListEntry({
          capabilities: testTaskCapabilities,
          tid,
          child_count: 0,
          browse_only: false,
          alive: false,
          isProcessing: false,
          resumable: true,
          input_state: "stopped" as const,
          agent_bound: true,
          status: "importable",
          import_workspaces: ["local"],
        }),
      });
    });
    await route("local");
    await publishServerStatus(3);
    await publishWindow();
    await act(() => {
      manager.loadMoreHistory(tid);
    });
    expect(connection.requestHistory).toHaveBeenLastCalledWith(
      tid,
      "local",
      6,
      9,
    );

    await flush(() => {
      startWindow(3, 2);
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        historyUser("earlier"),
        3,
        undefined,
        { base: null },
      );
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        historyUser("recent"),
        9,
        undefined,
        { base: null },
      );
      endHistory();
    });
    expect(currentTask()).toMatchObject({
      historyLength: 12,
      historyWindowStart: 3,
      historyWindowRequest: 6,
    });

    await route("another");
    expect(connection.requestHistory).toHaveBeenLastCalledWith(
      tid,
      "another",
      9,
      0,
    );
  });

  it("reuses an unanswered Load all budget on reload and preserves the recovered draft", async () => {
    path = `/source/project/task/${tid}`;
    vi.stubGlobal("location", { pathname: path });
    await act(() => {
      render(h(Probe, {}), root);
    });
    await publishServerStatus(3);
    await publishWindow();
    await flush(() => {
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        { ...historyUser("unpersisted"), pending: true },
        12,
      );
    });
    await act(() => {
      manager.loadAllHistory(tid);
    });
    await flush(() => {
      connection.onControlMessage({
        type: "task_reload",
        tid,
        reason: "continuation",
      });
    });
    expect(connection.requestHistory.mock.calls.slice(-2)).toEqual([
      [tid, "", 0, 0],
      [tid, "", 0, 0],
    ]);

    for (const [index, uuid] of ["recent", "newer replay"].entries()) {
      await flush(() => {
        startWindow(0, 1);
        deliverFixtureEvent(
          connection.onTaskMessage,
          tid,
          historyUser(uuid),
          0,
          undefined,
          { base: null },
        );
        endHistory();
      });
      expect(currentTask()).toMatchObject({
        historyLoaded: true,
        historyWindowStart: 0,
        historyRequests: index === 0 ? ["replace"] : [],
        messages: [{ uuid }],
      });
      expect(currentTask().recoveredDrafts.map(({ text }) => text)).toEqual(
        index === 0 ? [] : ["unpersisted"],
      );
    }
  });

  it("hands both recovered drafts to the composer after two inactive replays", async () => {
    async function route(open: boolean) {
      path = open ? `/source/project/task/${tid}` : "/source/project";
      vi.stubGlobal("location", { pathname: path });
      await act(() => {
        render(h(Probe, {}), root);
      });
    }

    await route(true);
    await publishServerStatus(3);
    await publishWindow();
    const reload = () => {
      connection.onControlMessage({
        type: "task_reload",
        tid,
        reason: "continuation",
      });
    };
    await flush(() => {
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        { ...historyUser("draft A"), pending: true },
        12,
      );
      reload();
      reload();
    });
    expect(connection.requestHistory).toHaveBeenCalledTimes(3);
    await route(false);
    await publishWindow();
    expect(currentTask().recoveredDrafts).toEqual([]);
    await publishWindow();
    expect(currentTask().recoveredDrafts.map(({ text }) => text)).toEqual([
      "draft A",
    ]);
    await route(true);

    await flush(() => {
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        { ...historyUser("draft B"), pending: true },
        12,
      );
      reload();
    });
    await route(false);
    await publishWindow();
    await route(true);
    expect(manager.activeTaskId).toBe(String(tid));
    expect(currentTask().recoveredDrafts.map(({ text }) => text)).toEqual([
      "draft A",
      "draft B",
    ]);
    await act(() => {
      manager.acknowledgeRecoveredDrafts(tid, 2);
    });
    expect(currentTask().recoveredDrafts).toEqual([]);
  });

  it.each([
    "active Load more",
    "inactive Load more",
    "inactive Load all",
  ] as const)(
    "renders the expanded window after %s and reload",
    async (mode) => {
      async function route(open: boolean) {
        path = open ? `/source/project/task/${tid}` : "/source/project";
        vi.stubGlobal("location", { pathname: path });
        await act(() => {
          render(h(Probe, {}), root);
        });
      }

      async function reply(start: number) {
        await flush(() => {
          startWindow(start, 1);
          deliverFixtureEvent(
            connection.onTaskMessage,
            tid,
            historyUser(`user-${start}`),
            start,
            undefined,
            { base: null },
          );
          endHistory();
        });
      }

      await route(true);
      await publishServerStatus(3);
      await reply(9);
      const all = mode === "inactive Load all";
      const inactive = mode !== "active Load more";
      await act(() => {
        if (all) manager.loadAllHistory(tid);
        else manager.loadMoreHistory(tid);
      });
      const expandedStart = all ? 0 : 3;
      await reply(expandedStart);

      if (inactive) await route(false);
      connection.requestHistory.mockClear();
      await flush(() => {
        connection.onControlMessage({
          type: "task_reload",
          tid,
          reason: "edit",
        });
      });
      if (inactive) {
        expect(connection.requestHistory).not.toHaveBeenCalled();
        await route(true);
      }

      // Model the server snapping forward to the first eligible boundary.
      const budget = connection.requestHistory.mock.lastCall![2];
      const cut = budget === 0 ? 0 : 12 - budget;
      await reply([0, 3, 9].find((start) => start >= cut)!);
      expect(currentTask()).toMatchObject({
        historyLoaded: true,
        historyWindowStart: expandedStart,
        messages: [{ uuid: `user-${expandedStart}` }],
      });
    },
  );

  it("discards a partially received Load all bundle when reconnecting", async () => {
    path = `/source/project/task/${tid}`;
    vi.stubGlobal("location", { pathname: path });
    await act(() => {
      render(h(Probe, {}), root);
    });
    await publishServerStatus(3);
    await publishWindow();
    await act(() => {
      manager.loadAllHistory(tid);
    });
    await flush(() => {
      startWindow(0, 4);
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        historyUser("partially-replayed"),
        0,
        undefined,
        { base: null },
      );
    });
    expect(currentTask()).toMatchObject({
      historyRequests: ["expand"],
      messages: [{ uuid: "recent" }],
    });

    connection.requestHistory.mockClear();
    await act(() => {
      connection.disconnect();
      connection.connect();
    });
    await publishTaskList();
    expect(connection.requestHistory).not.toHaveBeenCalled();
    await publishServerStatus(3);
    expect(connection.requestHistory).toHaveBeenCalledExactlyOnceWith(
      tid,
      "",
      3,
      0,
    );
    await publishWindow();
    expect(currentTask()).toMatchObject({
      historyLoaded: true,
      historyRequests: [],
      messages: [{ uuid: "recent" }],
    });
  });

  it("deduplicates a live event before Load all and retains the event immediately after it", async () => {
    await requestInitialHistory(2);
    await flush(() => {
      connection.onControlMessage({
        type: "task_history_start",
        outline: [],
        tid,
        total: 2,
        window_start: 1,
        history_length: 3,
        user_before_window: true,
        epoch: "test-epoch",
        generation: 1,
      });
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        historyUser("older"),
        1,
        undefined,
        { base: null },
      );
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        historyUser("recent"),
        2,
        undefined,
        { base: null },
      );
      endHistory();
    });
    await act(() => {
      manager.loadAllHistory(tid);
    });
    expect(connection.requestHistory).toHaveBeenLastCalledWith(tid, "", 0, 0);
    await flush(() => {
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        historyUser("live-before"),
        3,
        undefined,
        { base: null },
      );
      connection.onControlMessage({
        type: "task_history_start",
        outline: [],
        tid,
        total: 4,
        window_start: 0,
        history_length: 4,
        user_before_window: false,
        epoch: "test-epoch",
        generation: 1,
      });
      for (const [seq, uuid] of [
        "first",
        "older",
        "recent",
        "live-before",
      ].entries()) {
        deliverFixtureEvent(
          connection.onTaskMessage,
          tid,
          historyUser(uuid),
          seq,
          undefined,
          { base: null },
        );
      }
      endHistory();
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        historyUser("live-after"),
        4,
        undefined,
        { base: null },
      );
    });
    expect(currentTask()).toMatchObject({
      historyLoaded: true,
      historyWindowStart: 0,
      historyRequests: [],
      messages: ["first", "older", "recent", "live-before", "live-after"].map(
        (uuid) => ({ uuid }),
      ),
    });
  });

  it("discards a pre-window replacement before the next replay can reuse its sequence", async () => {
    await requestInitialHistory(3);
    const olderUser = {
      type: "item/started",
      item_type: "user_message",
      item_id: "older-user",
      uuid: "older-user",
      content: [{ type: "text", text: "Older prompt" }],
      history_boundary: { kind: "user", anchor: "older-user" },
    } satisfies ReplayEvent["event"];
    const laterUser = {
      ...olderUser,
      item_id: "later-user",
      uuid: "later-user",
      history_boundary: { kind: "user", anchor: "later-user" },
    } satisfies ReplayEvent["event"];

    await flush(() => {
      connection.onControlMessage({
        type: "task_history_start",
        outline: [],
        tid,
        total: 1,
        window_start: 2,
        history_length: 3,
        user_before_window: true,
        epoch: "test-epoch",
        generation: 1,
      });
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        laterUser,
        2,
        undefined,
        { base: null },
      );
      endHistory();
    });

    const before = currentTask();
    await flush(() => {
      deliverBoundaryPatch({ kind: "user", anchor: "stale-anchor" }, 1, 3);
    });
    expect(currentTask().messages).toBe(before.messages);
    expect(currentTask().historyCheckpoint?.length).toBe(4);

    await act(() => {
      manager.loadAllHistory(tid);
    });
    await flush(() => {
      connection.onControlMessage({
        type: "task_history_start",
        outline: [],
        tid,
        total: 2,
        window_start: 0,
        history_length: 3,
        user_before_window: false,
        epoch: "test-epoch",
        generation: 1,
      });
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        olderUser,
        1,
        undefined,
        { base: null },
      );
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        laterUser,
        2,
        undefined,
        { base: null },
      );
      endHistory();
    });
    expect(currentTask()).toMatchObject({
      historyLoaded: true,
      messages: [{ uuid: "older-user" }, { uuid: "later-user" }],
    });
    expect(currentTask().replacementEvents.get(1)).toMatchObject({
      history_boundary: { anchor: "older-user" },
    });
  });

  function completedHistory(task: TaskState): TaskState {
    return {
      ...task,
      historyCheckpoint: task.pendingCheckpoint,
      pendingCheckpoint: undefined,
      historyReloadCycle: undefined,
      historyLoaded: true,
      everLoaded: true,
      historyTotal: undefined,
      historyReceived: undefined,
      preReloadDrafts: undefined,
      historyRequests: [],
      historyReplyStarted: false,
      recoveredDrafts: [],
      sessionStatus: task.isProcessing ? task.sessionStatus : null,
    };
  }

  it("preserves a live agent acknowledgement through a history replay", async () => {
    await requestInitialHistory(3);
    const nonce = "queued";
    const event = {
      type: "item/started",
      item_type: "user_message",
      item_id: nonce,
      content: [{ type: "text", text: "Queued prompt" }],
    } satisfies ReplayEvent["event"];
    await flush(() => {
      connection.onUnconfirmedUserMessage(
        tid,
        event,
        nonce,
        undefined,
        true,
        undefined,
        undefined,
        null,
      );
    });
    expect(currentTask().messages.at(-1)).toMatchObject({ nonce, ackState: 2 });

    await flush(() => {
      startHistory();
      connection.onUnconfirmedUserMessage(
        tid,
        event,
        nonce,
        undefined,
        true,
        undefined,
        undefined,
        null,
      );
      endHistory();
    });
    expect(currentTask().messages.at(-1)).toMatchObject({ nonce, ackState: 2 });
  });

  it("publishes the loading view and reuses the first progress snapshot until replay ends", async () => {
    await requestInitialHistory(3);
    await flush(startHistory);
    const start = currentTask();
    expect(start).toMatchObject({
      historyLoaded: false,
      historyTotal: replayEvents.length,
      historyReceived: 0,
    });
    const expected = completedHistory(replayEvents.reduce(reduceEvent, start));

    await flush(() => {
      deliver(replayEvents[0]!);
    });
    const firstPublication = currentTask();
    for (let offset = 1; offset < replayEvents.length; offset += 20) {
      const chunk = replayEvents.slice(offset, offset + 20);
      await flush(() => {
        chunk.forEach(deliver);
      });

      const progress = currentTask();
      expect(progress.historyReceived).toBe(offset + chunk.length);
      expect(progress.messages).toBe(firstPublication.messages);
      expect(progress.blocks).toBe(firstPublication.blocks);
      expect(progress.itemIdMap).toBe(firstPublication.itemIdMap);
    }

    await flush(endHistory);
    expect(currentTask()).toEqual(expected);
  });

  it("replaces the trace ID when a new suggestion trace arrives", async () => {
    for (const traceId of ["id-1", "id-2"]) {
      await flush(() => {
        connection.onControlMessage({
          type: "suggestion_trace",
          tid,
          trace_id: traceId,
        });
      });
      expect(currentTask().suggestionTraceId).toBe(traceId);
    }
  });

  it("publishes a mid-replay title update immediately and resumes replay", async () => {
    await requestInitialHistory(3);
    await flush(startHistory);
    const start = currentTask();
    const first = replayEvents.slice(0, 50);
    const rest = replayEvents.slice(first.length);
    const title = "Renamed during replay";

    await flush(() => {
      first.forEach(deliver);
    });
    expectLoadingView(first.length);
    await flush(() => {
      connection.onControlMessage({ type: "title_update", tid, title });
    });
    const renamed = currentTask();
    expect(renamed).toMatchObject({
      title,
      historyLoaded: false,
      historyReceived: first.length,
    });
    const expectedAtRename = { ...first.reduce(reduceEvent, start), title };
    expect(renamed.messages).toEqual(expectedAtRename.messages);

    await flush(() => {
      rest.forEach(deliver);
    });
    expect(currentTask().messages).toBe(renamed.messages);
    await flush(endHistory);
    expect(currentTask()).toEqual(
      completedHistory(rest.reduce(reduceEvent, expectedAtRename)),
    );
  });

  it("publishes history progress and the same final replay while hidden", async () => {
    await requestInitialHistory(3);
    async function flushHidden(deliverMessage: () => void) {
      await act(deliverMessage);
      expect(frames.size).toBe(0);
      manager.store.forEachTask((task) => deepFreeze(task));
    }

    browserDocument.hidden = true;
    try {
      await flushHidden(startHistory);
      const start = currentTask();
      for (const [index, event] of replayEvents.entries()) {
        await flushHidden(() => {
          deliver(event);
        });
        expect(currentTask().historyReceived).toBe(index + 1);
        expectLoadingView(index + 1);
      }
      await flushHidden(endHistory);
      expect(currentTask()).toEqual(
        completedHistory(replayEvents.reduce(reduceEvent, start)),
      );
    } finally {
      browserDocument.hidden = false;
    }
  });

  it("ignores AskUserQuestion draft updates after CAS misses and prompt changes", async () => {
    const draft = {
      answers: [{ selectedOptions: [], other: true, customText: "" }],
      comment: "",
    };
    const snapshot = {
      type: "ask_user_question" as const,
      tid,
      tool_use_id: "ask",
      questions: [
        {
          multiSelect: false,
          header: "Choice",
          question: "Choose",
          options: [],
        },
      ],
      draft,
    };
    const update = {
      type: "ask_user_draft_updated" as const,
      tid,
      tool_use_id: "ask",
      old_draft: draft,
      new_draft: {
        ...draft,
        answers: [{ ...draft.answers[0]!, customText: "Remote" }],
      },
    };

    const withoutPrompt = currentTask();
    await flush(() => {
      connection.onControlMessage(update);
    });
    expect(currentTask()).toBe(withoutPrompt);

    await flush(() => {
      connection.onControlMessage(snapshot);
    });
    const pending = currentTask();
    await flush(() => {
      connection.onControlMessage({ ...update, tool_use_id: "stale" });
    });
    expect(currentTask()).toBe(pending);

    await act(() => {
      manager.editAskUserDraft(tid, "ask", {
        ...draft,
        answers: [{ ...draft.answers[0]!, customText: "Local" }],
      });
    });
    const edited = currentTask();
    await flush(() => {
      connection.onControlMessage(update);
    });
    expect(currentTask()).toBe(edited);
  });

  const permissionToolId = "awaiting-permission";

  it("ignores permission draft updates after CAS misses and prompt changes", async () => {
    const draft = { reasonOpen: true, reason: "" };
    const update = {
      type: "permission_draft_updated",
      tid,
      tool_use_id: permissionToolId,
      old_draft: draft,
      new_draft: { ...draft, reason: "Remote" },
    } as const;

    const withoutPrompt = currentTask();
    await flush(() => {
      connection.onControlMessage(update);
    });
    expect(currentTask()).toBe(withoutPrompt);

    await flush(() => {
      connection.onControlMessage({
        type: "permission_prompt",
        tid,
        tool_use_id: permissionToolId,
        tool_name: "Bash",
        name: "Bash",
        input: { command: "echo test" },
        draft,
      });
    });
    const pending = currentTask();
    await flush(() => {
      connection.onControlMessage({ ...update, tool_use_id: "stale" });
    });
    expect(currentTask()).toBe(pending);

    await act(() => {
      manager.editPermissionDraft(tid, permissionToolId, {
        ...draft,
        reason: "Local",
      });
    });
    const edited = currentTask();
    await flush(() => {
      connection.onControlMessage(update);
    });
    expect(currentTask()).toBe(edited);
  });

  async function submitPermission() {
    await flush(() => {
      connection.onControlMessage({
        type: "permission_prompt",
        draft: { reasonOpen: false, reason: "" },
        tid,
        tool_use_id: permissionToolId,
        tool_name: "Bash",
        name: "Bash",
        input: { command: "echo test" },
      });
    });
    await act(() => {
      manager.sendPermissionPromptResponse(tid, permissionToolId, "allow");
    });
    const submitted = currentTask().submittedPermission;
    expect(submitted?.toolUseId).toBe(permissionToolId);
    return submitted;
  }

  const permissionTool: ReplayEvent = {
    kind: "event",
    event: {
      type: "item/started",
      item_type: "tool_use",
      item_id: permissionToolId,
      name: "Bash",
    },
    seq: 101,
    ts: 101,
    refs: { rowBase: 101 },
  };

  function permissionStage(stage: "answered" | "accepted"): ReplayEvent {
    return {
      kind: "event",
      event: { type: "item/permission", item_id: permissionToolId, stage },
      seq: 102,
      ts: 102,
      refs: { base: 101 },
    };
  }

  function sessionView(acknowledge = manager.acknowledgeRecoveredDrafts) {
    const noop = () => {};
    return h(
      TaskStoreContext.Provider,
      { value: manager.store },
      h(OverlayProvider, {
        children: h(SessionView, {
          heicConversion: { available: false },
          getHeicConversion: () => ({ available: false }),
          uuid: currentTask().uuid,
          connectionStatus: "connected",
          tasksLoading: false,
          isActive: true,
          onSend: () => true,
          onInterrupt: noop,
          onKill: noop,
          onCloseStdin: noop,
          onResume: noop,
          onFork: noop,
          onUndo: noop,
          onUndoConfirm: noop,
          onUndoDismiss: noop,
          onAcknowledgeRecoveredDrafts: acknowledge,
          ordinaryDraftStore: manager.ordinaryDraftStore,
          draftImageUploads: createDraftImageUploads(vi.fn()),
          onAskUserDraftEdit: noop,
          onAskUserDraftSave: noop,
          onAskUserResponse: noop,
          onPermissionDraftEdit: noop,
          onPermissionDraftSave: noop,
          onPermissionPromptResponse: noop,
          onPermissionPromptCancelTimeout: noop,
          theme: "dark",
          onToggleTheme: noop,
          onToggleSidebar: noop,
        }),
      }),
    );
  }

  function renderSession() {
    return renderToString(sessionView());
  }

  it("clears the permission countdown while preserving a dirty local draft", async () => {
    const oldDraft = { reasonOpen: true, reason: "" };
    await flush(() => {
      connection.onControlMessage({
        type: "permission_prompt",
        tid,
        tool_use_id: permissionToolId,
        tool_name: "Bash",
        name: "Bash",
        input: { command: "echo test" },
        expires_at: Date.now() + 60_000,
        draft: oldDraft,
      });
    });
    const localDraft = { ...oldDraft, reason: "Local text" };
    await act(() => {
      manager.editPermissionDraft(tid, permissionToolId, localDraft);
    });
    expect(renderSession()).toContain("permission-prompt-timeout");

    await flush(() => {
      connection.onControlMessage({
        type: "permission_prompt_timeout_cancelled",
        tid,
        tool_use_id: permissionToolId,
      });
      connection.onControlMessage({
        type: "permission_draft_updated",
        tid,
        tool_use_id: permissionToolId,
        old_draft: oldDraft,
        new_draft: { ...oldDraft, reason: "Remote text" },
      });
    });

    expect(currentTask().pendingPermission?.draft).toEqual(localDraft);
    const html = renderSession();
    expect(html).not.toContain("permission-prompt-timeout");
    expect(html).toContain("Local text");
  });

  function expectLoadingView(expectedReceived: number) {
    const published = currentTask();
    const live = getLiveTaskForTest!(tid)!;
    expect(live.historyLoaded).toBe(false);
    expect(loadingView(published)).toEqual({
      permission: permissionAwaitingAgent(live),
      optimistic: live.messages
        .filter((row) => row.ackState === 4)
        .map((row) => row.nonce),
      hasMessages: live.messages.length > 0,
    });
    expect(published.historyReceived).toBe(expectedReceived);
    expect(published.historyTotal).toBe(live.historyTotal);
  }

  it("publishes each replace-replay change to the loading view", async () => {
    await requestInitialHistory(3);
    await act(() => {
      for (const prompt of ["receipt", "early echo", "control"])
        manager.send(currentTask().uuid, prompt);
    });
    const [receiptNonce, echoNonce, controlNonce] =
      loadingView(currentTask()).optimistic;
    await submitPermission();

    const step = async (received: number, receive: () => void) => {
      await flush(receive);
      expectLoadingView(received);
    };
    const receipt = (
      nonce: string | undefined,
      seq: number,
      base: number | null,
    ) => {
      connection.onUnconfirmedUserMessage(
        tid,
        historyUser("receipt"),
        nonce,
        "receipt-native",
        false,
        seq,
        undefined,
        base,
      );
    };
    await step(0, () => {
      startHistory(8);
    });
    expect(loadingView(currentTask()).optimistic).toHaveLength(3);
    await step(1, () => {
      receipt(receiptNonce, 1, null);
    });
    await step(2, () => {
      receipt("numeric-base-receipt", 2, 1);
    });
    await step(3, () => {
      connection.onTaskMessage(
        tid,
        { ...historyUser("early"), browser_nonce: echoNonce },
        3,
        3,
        { base: null },
      );
    });
    await step(4, () => {
      connection.onTaskMessage(
        tid,
        { ...historyUser("correlation-only"), correlation_id: controlNonce },
        4,
        4,
        { base: null },
      );
    });
    await step(5, () => {
      connection.onTaskMessage(
        tid,
        {
          type: "user_message/consumed",
          uuid: "receipt",
          correlation_id: receiptNonce,
          consumed_as: "steering",
        },
        5,
        5,
        { base: 1 },
      );
    });
    expect(loadingView(currentTask()).optimistic).toEqual([controlNonce]);
    // Sender controls flush synchronously.
    await act(() => {
      connection.onControlMessage({
        type: "cydo/submission_duplicate",
        tid,
        browser_nonce: controlNonce!,
        correlation_id: "duplicate",
      });
    });
    expectLoadingView(5);
    expect(loadingView(currentTask()).optimistic).toEqual([]);
    await act(() => {
      manager.send(currentTask().uuid, "Rejected during replay");
    });
    const rejected = loadingView(currentTask()).optimistic.at(-1)!;
    await act(() => {
      connection.onControlMessage({
        type: "cydo/submission_rejected",
        tid,
        correlation_id: rejected,
        kind: "session_ended",
        reason: "Rejected",
      });
    });
    expectLoadingView(5);
    expect(loadingView(currentTask()).optimistic).toEqual([]);
    await step(6, () => {
      receipt(echoNonce, 6, 3);
    });
    await step(7, () => {
      deliver(permissionTool);
    });
    expect(loadingView(currentTask()).permission?.toolUseId).toBe(
      permissionToolId,
    );
    await step(8, () => {
      deliver(permissionStage("accepted"));
    });
    expect(loadingView(currentTask()).permission).toBeUndefined();
    await flush(endHistory);
  });

  it.each(
    (["claude", "codex"] as const).flatMap((driver) =>
      [0, 7, 42, 673].map((seed) => ({ driver, seed })),
    ),
  )(
    "publishes every loading view for $driver replay seed $seed",
    async ({ driver, seed }) => {
      await requestInitialHistory(3);
      // replayStream generates an unbounded sequence of turns.
      const operations: ReplayOperation[] = [];
      for (const operation of replayStream(driver, seed)) {
        operations.push(operation);
        if (operations.length === 200) break;
      }
      const nonces = new Set(
        operations.flatMap((operation) => {
          if (operation.kind === "reject") return [operation.nonce];
          if (
            operation.kind === "event" &&
            operation.event.type === "item/started" &&
            operation.event.browser_nonce !== undefined
          )
            return [operation.event.browser_nonce];
          return [];
        }),
      );
      await act(() => {
        for (const nonce of nonces) {
          const allocate = vi
            .spyOn(crypto, "randomUUID")
            .mockReturnValueOnce(nonce as ReturnType<Crypto["randomUUID"]>);
          try {
            manager.send(currentTask().uuid, nonce);
          } finally {
            allocate.mockRestore();
          }
        }
      });
      await flush(() => {
        startHistory(
          operations.filter((operation) => operation.kind !== "reject").length,
        );
      });
      expect(loadingView(currentTask()).optimistic).toEqual([...nonces]);
      expectLoadingView(0);
      const sequenceByOriginal = new Map<number, number>();
      let seq = 0;
      const remap = (base: number | null | undefined) =>
        base == null ? base : sequenceByOriginal.get(base)!;
      for (const operation of operations) {
        if (operation.kind === "event") {
          sequenceByOriginal.set(operation.seq, seq);
          const refs = operation.refs;
          await flush(() => {
            deliver({
              ...operation,
              seq: seq++,
              refs: refs && {
                ...refs,
                base: remap(refs.base),
                anchorBase: remap(refs.anchorBase),
                launcherBase: remap(refs.launcherBase),
                rowBase: remap(refs.rowBase),
                confirmedBases: refs.confirmedBases?.map(
                  (base) => sequenceByOriginal.get(base)!,
                ),
              },
            });
          });
        } else if (operation.kind === "boundary") {
          await flush(() => {
            deliverBoundaryPatch(
              operation.event.history_boundary ?? null,
              sequenceByOriginal.get(operation.seq)!,
              seq++,
            );
          });
        } else {
          await act(() => {
            connection.onControlMessage({
              type: "cydo/submission_rejected",
              tid,
              correlation_id: operation.nonce,
              kind: "session_ended",
              reason: "Rejected",
            });
          });
        }
        expectLoadingView(seq);
      }
      await flush(endHistory);
      expect(loadingView(currentTask()).optimistic).toEqual([]);
    },
  );

  it("shows the submitted permission as soon as its block replays", async () => {
    await requestInitialHistory(3);
    const submitted = await submitPermission();
    await flush(startHistory);
    await flush(() => {
      deliver(permissionTool);
      deliver(permissionStage("answered"));
    });

    expect(currentTask().historyLoaded).toBe(false);
    expect(permissionAwaitingAgent(currentTask())).toBe(submitted);
    expect(renderSession()).toContain("permission-prompt-sending");
    await flush(endHistory);
    expect(renderSession()).toContain("permission-prompt-sending");
  });

  it("clears the submitted permission as soon as acceptance replays", async () => {
    await requestInitialHistory(3);
    await flush(startHistory);
    const start = currentTask();
    const earlyEvents = replayEvents.slice(0, 5);
    await flush(() => {
      earlyEvents.forEach(deliver);
    });
    await flush(() => {
      deliver(permissionTool);
    });
    const submitted = await submitPermission();
    expect(permissionAwaitingAgent(currentTask())).toBe(submitted);
    expect(renderSession()).toContain("permission-prompt-sending");

    const accepted = permissionStage("accepted");
    await flush(() => {
      deliver(accepted);
    });
    expect(currentTask().historyLoaded).toBe(false);
    expect(permissionAwaitingAgent(currentTask())).toBeUndefined();
    expect(renderSession()).not.toContain("permission-prompt-sending");

    await flush(endHistory);
    const reduced = [...earlyEvents, permissionTool, accepted].reduce(
      reduceEvent,
      start,
    );
    expect(currentTask()).toEqual(
      completedHistory({
        ...reduced,
        pendingPermission: null,
        submittedPermission: submitted,
        isProcessing: true,
      }),
    );
  });

  it("keeps the same write batch open until the replay is published", async () => {
    await requestInitialHistory(3);
    const submitted = await submitPermission();
    await flush(startHistory);
    await flush(() => {
      deliver(replayEvents[0]!);
    });
    const object = vi.spyOn(WriteBatch.prototype, "object");
    const close = vi.spyOn(WriteBatch.prototype, "close");
    try {
      await flush(() => {
        replayEvents.slice(1, 50).forEach(deliver);
      });
      expect(object).toHaveBeenCalled();
      const [batch] = object.mock.contexts;
      expect(currentTask().submittedPermission).toBe(submitted);
      expect(permissionAwaitingAgent(currentTask())).toBeUndefined();
      expect(close).not.toHaveBeenCalled();

      object.mockClear();
      await flush(() => {
        replayEvents.slice(50).forEach(deliver);
      });
      expect(object).toHaveBeenCalled();
      expect(new Set(object.mock.contexts)).toEqual(new Set([batch]));
      expect(close).not.toHaveBeenCalled();

      await flush(endHistory);
      expect(close).toHaveBeenCalledTimes(1);
      expect(close.mock.contexts[0]).toBe(batch);
    } finally {
      object.mockRestore();
      close.mockRestore();
    }
  });

  it("closes the replay batch and clears the task store on unmount before the connection closes", async () => {
    await requestInitialHistory(3);
    await flush(startHistory);
    await flush(() => {
      deliver(replayEvents[0]!);
    });
    expect(currentTask()).toMatchObject({
      historyLoaded: false,
      historyReceived: 1,
    });

    await flush(() => {
      deliver(replayEvents[1]!);
    });
    const close = vi.spyOn(WriteBatch.prototype, "close");
    const disconnect = vi
      .spyOn(connection, "disconnect")
      .mockImplementation(() => {
        expect(close).toHaveBeenCalledOnce();
        expect(manager.getByTid(tid)).toBeUndefined();
      });
    try {
      await act(() => {
        render(null, root);
        expect(disconnect).toHaveBeenCalledOnce();
      });
    } finally {
      disconnect.mockRestore();
      close.mockRestore();
      // Deliver the delayed close after checking synchronous teardown.
      connection.onStatusChange("disconnected");
    }
  });

  it.each([false, true])(
    "keeps both withdrawal confirmations until acknowledged (staged replay: %s)",
    async (staged) => {
      await requestInitialHistory(3);
      await publishWindow();
      const first = "First withdrawn prompt";
      const second = "Second withdrawn prompt";
      await act(() => {
        manager.send(currentTask().uuid, first);
      });
      const firstNonce = connection.sendMessage.mock.lastCall![2];
      await act(() => {
        manager.send(currentTask().uuid, second);
      });
      const secondNonce = connection.sendMessage.mock.lastCall![2];
      await act(() => {
        manager.unsendMessage(tid, firstNonce);
        manager.unsendMessage(tid, secondNonce);
      });
      expect(connection.unsendMessage.mock.calls).toEqual([
        [tid, firstNonce],
        [tid, secondNonce],
      ]);

      const confirm = (nonce: string) => {
        deliverFixtureEvent(
          connection.onTaskMessage,
          tid,
          {
            type: "user_message/consumed",
            uuid: nonce,
            consumed_as: "cancelled",
            correlation_id: nonce,
          },
          undefined,
          undefined,
          { base: null },
        );
      };
      const firstDraft = { seq: 1, text: first };
      const secondDraft = { seq: 2, text: second };

      if (!staged) {
        await flush(() => {
          confirm(firstNonce);
          confirm(secondNonce);
        });
        expect(currentTask().recoveredDrafts).toEqual([
          firstDraft,
          secondDraft,
        ]);
        const acknowledge = vi.fn(manager.acknowledgeRecoveredDrafts);
        const composerRoot = document.createElement("div");
        document.body.appendChild(composerRoot);
        try {
          await act(() => {
            render(withTaskLinks(sessionView(acknowledge)), composerRoot);
          });
          expect(composerRoot.querySelector("textarea")?.value).toBe(
            `${second}\n\n${first}`,
          );
          expect(acknowledge).toHaveBeenCalledExactlyOnceWith(
            tid,
            secondDraft.seq,
          );
          expect(currentTask().recoveredDrafts).toEqual([]);
          expect(getLiveTaskForTest!(tid)?.recoveredDrafts).toEqual([]);
        } finally {
          await act(() => {
            render(null, composerRoot);
          });
          composerRoot.remove();
        }
        return;
      }

      await flush(() => {
        confirm(firstNonce);
      });
      expect(currentTask().recoveredDrafts).toEqual([firstDraft]);
      await act(() => {
        manager.loadMoreHistory(tid);
      });
      await flush(() => {
        startWindow(6, 1);
      });
      await flush(() => {
        confirm(secondNonce);
      });
      expect(currentTask().recoveredDrafts).toEqual([firstDraft]);
      expect(getLiveTaskForTest!(tid)?.recoveredDrafts).toEqual([
        firstDraft,
        secondDraft,
      ]);

      await act(() => {
        manager.acknowledgeRecoveredDrafts(tid, firstDraft.seq);
        manager.acknowledgeRecoveredDrafts(tid, firstDraft.seq);
      });
      expect(currentTask().recoveredDrafts).toEqual([firstDraft]);
      await flush(() => {
        deliverFixtureEvent(
          connection.onTaskMessage,
          tid,
          historyUser("earlier"),
          6,
          undefined,
          { base: null },
        );
        endHistory();
      });
      expect(currentTask().recoveredDrafts).toEqual([secondDraft]);
    },
  );

  it("leaves a typed composer draft unchanged when withdrawing an image-only message", async () => {
    await requestInitialHistory(3);
    await publishWindow(10);
    const image = { id: "image", name: "image.png", media_type: "image/png" };
    const draftImages = { images: [image], seq: 1 };
    await act(() => {
      connection.onControlMessage({
        type: "draft_images_updated",
        tid,
        draft_images: draftImages,
      });
    });
    const { outbox } = await import("./outbox");
    vi.spyOn(outbox, "add").mockReturnValueOnce(true);
    await act(() => {
      manager.send(currentTask().uuid, "", [image]);
    });
    const [sentTid, content, nonce] = connection.sendMessage.mock.lastCall!;
    expect(sentTid).toBe(tid);
    expect(content).toEqual([{ type: "draft_image", id: image.id }]);

    const composerRoot = document.createElement("div");
    document.body.appendChild(composerRoot);
    const display = () => {
      render(withTaskLinks(sessionView()), composerRoot);
    };
    try {
      await act(display);
      const textarea = composerRoot.querySelector("textarea")!;
      const typed = "Typed while waiting";
      await act(() => {
        manager.unsendMessage(tid, nonce);
        textarea.value = typed;
        textarea.dispatchEvent(new Event("input", { bubbles: true }));
      });
      expect(connection.unsendMessage).toHaveBeenCalledWith(tid, nonce);
      expect(manager.ordinaryDraftStore.read(currentTask().uuid)).toBe(typed);
      await act(() => {
        for (const [id, callback] of frames) {
          frames.delete(id);
          callback(0);
        }
      });
      await flush(() => {
        connection.onUnconfirmedUserMessage(
          tid,
          { ...historyUser(nonce), pending: true },
          nonce,
          nonce,
          false,
          10,
          nonce,
          null,
        );
        deliverFixtureEvent(
          connection.onTaskMessage,
          tid,
          {
            type: "user_message/consumed",
            uuid: nonce,
            consumed_as: "cancelled",
            correlation_id: nonce,
          },
          11,
          undefined,
          { base: 10 },
        );
      });
      const queued = currentTask().recoveredDrafts;
      await act(display);

      expect(textarea.value).toBe(typed);
      expect(
        currentTask().messages.some((message) => message.nonce === nonce),
      ).toBe(false);
      expect(currentTask().serverDraftImages).toEqual(draftImages);
      expect(
        composerRoot.querySelector(".image-previews img")?.getAttribute("src"),
      ).toBe(`/_/api/draft-image?tid=${tid}&id=${image.id}`);
      expect(queued).toEqual([]);
      expect(currentTask().recoveredDrafts).toEqual([]);
      expect(currentTask().recoveredDraftSeq).toBe(0);
    } finally {
      await act(() => {
        render(null, composerRoot);
      });
      composerRoot.remove();
    }
  });

  it.each([false, true])(
    "converges after one receipt (agent acked=%s), echo and consumption",
    async (acked) => {
      const text = "Send once";
      await completeInitialHistory();
      await act(() => {
        manager.send(currentTask().uuid, text);
      });
      const nonce = connection.sendMessage.mock.lastCall![2];
      const expectedId = `user-nonce-${nonce}`;
      const nativeUuid = "native-echo";
      const serverContent = [{ type: "text" as const, text: "Framed prompt" }];
      const meta = {
        label: "Session start",
        bodyVar: "task_description",
        vars: { task_description: text },
      };
      const receipt = {
        type: "item/started",
        item_type: "user_message",
        item_id: "cc-user-msg",
        pending: true,
        content: serverContent,
        meta,
      } satisfies ReplayEvent["event"] & { meta: typeof meta };
      const echo = {
        type: "item/started",
        item_type: "user_message",
        item_id: "cc-user-msg",
        content: [{ type: "text", text }],
        pending: false,
        is_replay: true,
        browser_nonce: nonce,
        uuid: nativeUuid,
      } satisfies ReplayEvent["event"];
      const userRows = () =>
        getLiveTaskForTest!(tid)!.messages.filter((row) => row.type === "user");

      async function receive() {
        const snapshots = [];
        await flush(() => {
          connection.onUnconfirmedUserMessage(
            tid,
            receipt,
            nonce,
            nativeUuid,
            acked,
            0,
            nonce,
            null,
          );
        });
        expect(userRows()).toEqual([
          expect.objectContaining({
            id: expectedId,
            content: serverContent,
            cydoMeta: meta,
            seq: 0,
            originSeq: 0,
            ackState: acked ? 2 : 3,
          }),
        ]);
        snapshots.push(userRows().map((row) => ({ ...row })));
        await flush(() => {
          connection.onTaskMessage(tid, echo, 1, 1, {
            base: 0,
            echoPending: true,
          });
        });
        expect(userRows()).toEqual([
          expect.objectContaining({
            id: expectedId,
            originSeq: 1,
            echoPending: true,
            cydoMeta: meta,
          }),
        ]);
        snapshots.push(userRows().map((row) => ({ ...row })));
        await flush(() => {
          connection.onTaskMessage(
            tid,
            {
              type: "user_message/consumed",
              uuid: "different-consumption-identity",
              correlation_id: nonce,
              consumed_as: "steering",
              native_uuid: nativeUuid,
            },
            2,
            2,
            { base: 1 },
          );
        });
        expect(userRows()).toEqual([
          expect.objectContaining({
            id: expectedId,
            originSeq: 1,
            isSteering: true,
            pending: undefined,
          }),
        ]);
        snapshots.push(userRows().map((row) => ({ ...row })));
        return snapshots;
      }

      expect(userRows()).toHaveLength(1);
      expect(userRows()[0]!.id).toBe(expectedId);
      const initiating = await receive();

      await act(() => {
        render(null, root);
      });
      await act(() => {
        render(h(Probe, {}), root);
      });
      await publishTaskList();
      expect(userRows()).toEqual([]);
      await requestInitialHistory(3);
      await flush(() => {
        connection.onControlMessage({
          type: "task_history_start",
          epoch: "test-epoch",
          generation: 1,
          outline: [],
          tid,
          total: 3,
          window_start: 0,
          history_length: 3,
          user_before_window: false,
        });
      });
      expect(await receive()).toEqual(initiating);
      await flush(endHistory);
      expect(
        currentTask().messages.filter((row) => row.type === "user"),
      ).toEqual(initiating.at(-1));
    },
  );

  it("restores a locally withdrawn prompt when the confirmation is replayed", async () => {
    const text = "Restore my queued prompt";
    await completeInitialHistory();
    await act(() => {
      manager.send(currentTask().uuid, text);
    });
    const nonce = connection.sendMessage.mock.lastCall![2];
    await act(() => {
      manager.unsendMessage(tid, nonce);
    });
    expect(connection.unsendMessage).toHaveBeenCalledWith(tid, nonce);

    path = `/source/project/task/${tid}`;
    vi.stubGlobal("location", { pathname: path });
    await flush(() => {
      connection.onControlMessage({ type: "task_reload", tid, reason: "edit" });
    });
    expect(connection.requestHistory).toHaveBeenLastCalledWith(tid, "", 3, 0);
    await flush(() => {
      connection.onControlMessage({
        type: "task_history_start",
        outline: [],
        tid,
        total: 3,
        window_start: 0,
        history_length: 3,
        user_before_window: false,
        epoch: "test-epoch",
        generation: 1,
      });
    });
    await flush(() => {
      deliver({ ...replayEvents[0]!, seq: 0 });
    });
    await flush(() => {
      deliver({ ...replayEvents[1]!, seq: 1 });
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        {
          type: "user_message/consumed",
          uuid: "queued-prompt",
          consumed_as: "cancelled",
          correlation_id: nonce,
        },
        2,
        1,
        { base: null },
      );
    });

    expect(currentTask()).toMatchObject({
      historyLoaded: false,
      historyReceived: 3,
      recoveredDrafts: [{ seq: 1, text: text }],
      recoveredDraftSeq: 1,
    });

    const historyOperations = { fork: {}, undo: {} };
    await flush(() => {
      connection.onControlMessage({
        type: "history_operations",
        tid,
        history_operations: historyOperations,
      });
      endHistory();
    });
    expect(currentTask()).toMatchObject({
      historyLoaded: true,
      historyReceived: undefined,
      historyOperations,
      recoveredDrafts: [{ seq: 1, text: text }],
      recoveredDraftSeq: 1,
    });
  });

  it.each([true, false])(
    "only restores the withdrawn draft for its requester across a normal reload (requester %s)",
    async (requester) => {
      await requestInitialHistory(3);
      const prompt = "Withdraw this queued prompt";
      const queued = {
        type: "item/started",
        item_type: "user_message",
        item_id: "cc-user-msg",
        pending: true,
        content: [{ type: "text", text: prompt }],
      } satisfies ReplayEvent["event"];
      const nonce = "withdraw-reset-nonce";
      await flush(() => {
        startHistory(1);
        connection.onUnconfirmedUserMessage(
          tid,
          queued,
          nonce,
          undefined,
          false,
          undefined,
          undefined,
          null,
        );
        endHistory();
      });
      expect(currentTask().messages).toContainEqual(
        expect.objectContaining({ nonce, ackState: 3 }),
      );
      if (requester) {
        await act(() => {
          manager.unsendMessage(tid, nonce);
        });
        expect(connection.unsendMessage).toHaveBeenCalledWith(tid, nonce);
      }
      path = `/source/project/task/${tid}`;
      vi.stubGlobal("location", { pathname: path });
      await flush(() => {
        connection.onControlMessage({
          type: "task_reload",
          tid,
          reason: "exit",
        });
      });
      await flush(() => {
        startHistory(1);
        deliverFixtureEvent(
          connection.onTaskMessage,
          tid,
          {
            type: "user_message/consumed",
            uuid: "withdrawn-native",
            consumed_as: "cancelled",
            correlation_id: nonce,
          },
          0,
          1,
          { base: null },
        );
        endHistory();
      });
      expect(currentTask().recoveredDrafts.map(({ text }) => text)).toEqual(
        requester ? [prompt] : [],
      );
    },
  );

  it.each(["requesting tab", "fresh tab", "reloaded requester"] as const)(
    "restores a withdrawn draft only for its requester (%s)",
    async (tab) => {
      const text = "Restore my queued prompt";
      let nonce = "old-cancellation";
      if (tab !== "fresh tab") {
        await completeInitialHistory();
        await act(() => {
          manager.send(currentTask().uuid, text);
        });
        nonce = connection.sendMessage.mock.lastCall![2]!;
        await act(() => {
          manager.unsendMessage(tid, nonce);
        });
      }
      if (tab === "reloaded requester") {
        await act(() => {
          render(null, root);
        });
        await act(() => {
          render(h(Probe, {}), root);
        });
        await publishServerStatus(3);
        await publishTaskList();
      }
      const confirm = () => {
        deliverFixtureEvent(
          connection.onTaskMessage,
          tid,
          {
            type: "user_message/consumed",
            uuid: "queued-prompt",
            consumed_as: "cancelled",
            correlation_id: nonce,
          },
          0,
          1,
          { base: null },
        );
      };
      if (tab === "requesting tab") {
        await flush(confirm);
        expect(currentTask().recoveredDrafts.map(({ text }) => text)).toEqual([
          text,
        ]);
      } else {
        if (tab === "fresh tab") await requestInitialHistory(3);
        await flush(() => {
          startHistory(1);
          confirm();
          endHistory();
        });
        expect(currentTask().recoveredDrafts).toEqual([]);
      }
    },
  );

  it("keeps a root pending message when a nested replay echo matches its text", async () => {
    await requestInitialHistory(3);
    const user = {
      type: "item/started",
      item_type: "user_message",
      item_id: "same",
      content: [{ type: "text", text: "same" }],
    } satisfies ReplayEvent["event"];
    await flush(() => {
      startHistory(2);
      connection.onUnconfirmedUserMessage(
        tid,
        user,
        "root-nonce",
        undefined,
        undefined,
        undefined,
        undefined,
        null,
      );
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        {
          ...user,
          uuid: "child-user",
          parent_tool_use_id: "child-scope",
          is_replay: true,
          is_sidechain: true,
        },
        1,
        undefined,
        { base: null },
      );
      endHistory();
    });
    expect(
      currentTask().messages.filter((row) => row.type === "user"),
    ).toMatchObject([
      { nonce: "root-nonce", ackState: 3, pending: true },
      { uuid: "child-user", parentToolUseId: "child-scope" },
    ]);
  });

  describe("wire stderr adjacency", () => {
    it("groups live stderr the same as persisted replay across a live session status", async () => {
      await requestInitialHistory(3);
      const first = { type: "process/stderr", text: "first" } as const;
      const second = { type: "process/stderr", text: "second" } as const;
      await flush(() => {
        startHistory(0);
        endHistory();
        deliverFixtureEvent(connection.onTaskMessage, tid, first, 0);
        // The pipeline broadcasts status without a sequence and does not
        // include it in the stored bundle.
        deliverFixtureEvent(connection.onTaskMessage, tid, {
          type: "session/status",
          status: "busy",
        });
        deliverFixtureEvent(connection.onTaskMessage, tid, second, 1);
      });
      const stderrContent = () =>
        currentTask()
          .messages.filter(({ subtype }) => subtype === "stderr")
          .map(({ content }) => content);
      const live = stderrContent();
      expect(currentTask().sessionStatus).not.toBeNull();

      path = `/source/project/task/${tid}`;
      vi.stubGlobal("location", { pathname: path });
      await flush(() => {
        connection.onControlMessage({
          type: "task_reload",
          tid,
          reason: "exit",
        });
      });
      await flush(() => {
        startHistory(2);
        deliverFixtureEvent(connection.onTaskMessage, tid, first, 0);
        deliverFixtureEvent(connection.onTaskMessage, tid, second, 1);
        endHistory();
      });
      expect(stderrContent()).toEqual([
        [{ type: "text", text: "first\nsecond" }],
      ]);
      expect(live).toEqual(stderrContent());
    });

    it.each([false, true])(
      "separates stderr around an unconfirmed user frame (live=%s)",
      async (live) => {
        await requestInitialHistory(3);
        await flush(() => {
          startHistory(live ? 1 : 3);
          deliverFixtureEvent(
            connection.onTaskMessage,
            tid,
            { type: "process/stderr", text: "first" },
            0,
          );
          if (live)
            connection.onControlMessage({ type: "task_history_end", tid });
        });
        await flush(() => {
          connection.onUnconfirmedUserMessage(
            tid,
            {
              type: "item/started",
              item_type: "user_message",
              item_id: "pending",
              content: [{ type: "text", text: "intervening user input" }],
            },
            "new-submission",
            undefined,
            undefined,
            1,
            undefined,
            null,
          );
          deliverFixtureEvent(
            connection.onTaskMessage,
            tid,
            { type: "process/stderr", text: "second" },
            2,
          );
          if (!live)
            connection.onControlMessage({ type: "task_history_end", tid });
        });
        expect(currentTask().historyLoaded).toBe(true);
        expect(currentTask().messages.map((message) => message.type)).toEqual([
          "system",
          "user",
          "system",
        ]);
      },
    );

    it.each(["inside", "outside"] as const)(
      "separates stderr across a stored receipt whose numeric base is %s the window",
      async (target) => {
        await requestInitialHistory(3);
        await flush(() => {
          const hasTarget = target === "inside";
          startWindow(hasTarget ? 9 : 10, hasTarget ? 2 : 1, 11);
          if (target === "inside")
            deliverFixtureEvent(
              connection.onTaskMessage,
              tid,
              { ...historyUser("older"), correlation_id: "matched-nonce" },
              9,
              undefined,
              { base: null },
            );
          deliverFixtureEvent(
            connection.onTaskMessage,
            tid,
            { type: "process/stderr", text: "first" },
            10,
          );
          endHistory();
        });
        await flush(() => {
          connection.onUnconfirmedUserMessage(
            tid,
            historyUser("receipt"),
            "matched-nonce",
            undefined,
            true,
            11,
            "matched-nonce",
            target === "inside" ? 9 : 8,
          );
          deliverFixtureEvent(
            connection.onTaskMessage,
            tid,
            { type: "process/stderr", text: "second" },
            12,
          );
        });
        expect(
          currentTask()
            .messages.filter((row) => row.subtype === "stderr")
            .map((row) => row.content),
        ).toEqual([
          [{ type: "text", text: "first" }],
          [{ type: "text", text: "second" }],
        ]);
      },
    );

    it.each(["turn/working", "receipt"] as const)(
      "keeps stderr grouped across a buffered pre-window %s frame",
      async (kind) => {
        await requestInitialHistory(3);
        await flush(() => {
          startWindow(2, 1, 3);
          deliverFixtureEvent(
            connection.onTaskMessage,
            tid,
            { type: "process/stderr", text: "first" },
            2,
          );
          endHistory();
        });
        await flush(() => {
          if (kind === "receipt")
            connection.onUnconfirmedUserMessage(
              tid,
              historyUser("buffered"),
              "buffered-nonce",
              undefined,
              false,
              1,
              undefined,
              null,
            );
          else
            deliverFixtureEvent(
              connection.onTaskMessage,
              tid,
              { type: "turn/working" },
              1,
            );
          deliverFixtureEvent(
            connection.onTaskMessage,
            tid,
            { type: "process/stderr", text: "second" },
            3,
          );
        });
        expect(
          currentTask().messages.map(({ subtype, seq, content }) => ({
            subtype,
            seq,
            content,
          })),
        ).toEqual([
          {
            subtype: "stderr",
            seq: [2, 3],
            content: [{ type: "text", text: "first\nsecond" }],
          },
        ]);
      },
    );

    it("merges adjacent wire stderr even when an optimistic user row is inserted locally", async () => {
      await flush(() => {
        deliverFixtureEvent(
          connection.onTaskMessage,
          tid,
          { type: "process/stderr", text: "first" },
          0,
        );
      });
      await act(() => {
        manager.send(currentTask().uuid, "local optimistic message");
      });
      await flush(() => {
        deliverFixtureEvent(
          connection.onTaskMessage,
          tid,
          { type: "process/stderr", text: "second" },
          1,
        );
      });
      const rows = currentTask().messages;
      expect(rows.map((row) => row.type)).toEqual(["system", "user"]);
      expect(rows[0]?.content).toEqual([
        { type: "text", text: "first\nsecond" },
      ]);
    });
  });
});
