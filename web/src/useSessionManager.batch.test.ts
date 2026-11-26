import { PROTOCOL_FINGERPRINT } from "./generated/protocol";
import { OverlayProvider } from "./overlay";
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
import type { Connection } from "./connection";
import { reduceMessage, replaceHistoryBoundary } from "./sessionReducer";
import { isReplaying } from "./taskFrames";
import { deepFreeze } from "./testing/deepFreeze";
import { replayStream, type ReplayOperation } from "./testing/replayStreams";
import type { TaskState } from "./types";
import { useTaskManager, type TaskManager } from "./useSessionManager";
import { WriteBatch } from "./writeBatch";

beforeAll(() => {
  configureTreeSitterAssets(installedTreeSitterBytes);
});

const tid = 42;
let path: string;
const frames = new Map<number, FrameRequestCallback>();
const addToast = vi.fn();
let frameId = 0;
let root: Element;
let manager: TaskManager;
let connection: InstanceType<typeof MockConnection>;

const browserDocument = vi.hoisted(() => {
  vi.stubGlobal("CSS", { supports: () => false });
  const document = {
    hidden: false,
    querySelector: () => null,
    addEventListener: vi.fn(),
    removeEventListener: vi.fn(),
  };
  vi.stubGlobal("document", document);
  return document;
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

vi.mock("./outbox", async (importOriginal) => ({
  ...(await importOriginal<typeof import("./outbox")>()),
  outbox: {
    all: () => [],
    byTid: () => [],
    acceptSend: vi.fn(),
    add: vi.fn(),
    removeForTask: vi.fn(),
  },
}));

// The hook assigns the callbacks when it connects.
const MockConnection = vi.hoisted(
  () =>
    class MockConnection {
      onTaskMessage!: NonNullable<Connection["onTaskMessage"]>;
      onHistoryBoundaryReplaced!: NonNullable<
        Connection["onHistoryBoundaryReplaced"]
      >;
      onUnconfirmedUserMessage!: NonNullable<
        Connection["onUnconfirmedUserMessage"]
      >;
      onControlMessage!: NonNullable<Connection["onControlMessage"]>;
      onStatusChange!: NonNullable<Connection["onStatusChange"]>;

      readonly requestTaskTypes = vi.fn<Connection["requestTaskTypes"]>();
      readonly sendMessage = vi.fn<Connection["sendMessage"]>();
      readonly sendAskUserResponse = vi.fn<Connection["sendAskUserResponse"]>();
      readonly sendPermissionPromptResponse =
        vi.fn<Connection["sendPermissionPromptResponse"]>();
      readonly unsendMessage = vi.fn<Connection["unsendMessage"]>();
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

function deliver({ event, seq, ts }: ReplayEvent) {
  connection.onTaskMessage(tid, event, seq, ts);
}

function reduceEvent(task: TaskState, { event, seq, ts }: ReplayEvent) {
  const next = reduceMessage(task, event, seq, ts);
  if (
    !isReplaying(task) &&
    (event.type === "turn/result" || event.type === "process/exit")
  ) {
    return { ...next, isProcessing: false };
  }
  if (
    (event.type === "item/started" || event.type === "turn/stop") &&
    event.history_boundary
  ) {
    return replaceHistoryBoundary(next, event, seq);
  }
  return next;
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
  deepFreeze(manager.tasks);
}

function publishServerStatus(initialEvents: number) {
  return flush(() => {
    connection.onControlMessage({
      type: "server_status",
      protocol_fingerprint: PROTOCOL_FINGERPRINT,
      dev_mode: false,
      build_id: "",
      ui: {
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
    vi.stubGlobal("document", browserDocument);
    const session = new Map<string, string>();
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
    root = {
      nodeType: 1,
      namespaceURI: "http://www.w3.org/1999/xhtml",
      firstChild: null,
      childNodes: [],
      insertBefore: vi.fn(),
      removeChild: vi.fn(),
    } as unknown as Element;

    await act(() => {
      render(h(Probe, {}), root);
    });
    await flush(() => {
      connection.onControlMessage({ type: "workspaces_list", workspaces: [] });
      connection.onControlMessage({
        type: "tasks_list",
        complete: true,
        tasks: [
          {
            tid,
            child_count: 0,
            alive: true,
            resumable: false,
            isProcessing: true,
            status: "active",
          },
        ],
      });
    });
    expect(currentTask()).toBeDefined();
  });

  afterEach(async () => {
    await act(() => {
      render(null, root);
    });
    frames.clear();
    vi.unstubAllGlobals();
  });

  describe("sidebar projection", () => {
    beforeEach(async () => {
      await flush(() => {
        connection.onControlMessage({
          type: "workspaces_list",
          workspaces: [
            { name: "source", projects: [{ name: "project", path }] },
          ],
        });
      });
    });

    const updateActivity = (last_active: number) =>
      flush(() => {
        connection.onControlMessage({
          type: "task_updated",
          task: {
            tid,
            child_count: 0,
            alive: true,
            resumable: false,
            isProcessing: true,
            status: "active",
            workspace: "source",
            project_path: path,
            last_active,
          },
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
            history: { initial_events: 1000 },
            usage: { coloring: "pace", remaining: false },
            sidebar: { order: "oldest_first", sort },
          },
          heic_conversion: { available: false },
          auth_enabled: false,
        });
      });

    it("keeps the creation projection stable across an activity-only update", async () => {
      await updateActivity(100);
      const before = manager.sidebarTasks;
      expect(before).toHaveLength(1);
      expect(before[0]).not.toHaveProperty("lastActive");

      await updateActivity(200);
      expect(currentTask().lastActive).toBe(200);
      expect(manager.sidebarTasks).toBe(before);
    });

    it("publishes activity changes during activity sort and omits activity again after switching back", async () => {
      await updateActivity(100);
      await setSort("activity");
      const before = manager.sidebarTasks;
      expect(before).toMatchObject([{ tid, lastActive: 100 }]);

      await updateActivity(200);
      expect(manager.sidebarTasks).not.toBe(before);
      expect(manager.sidebarTasks).toMatchObject([{ tid, lastActive: 200 }]);

      await setSort("creation");
      expect(manager.sidebarTasks).toMatchObject([{ tid }]);
      expect(manager.sidebarTasks[0]).not.toHaveProperty("lastActive");
    });
  });

  it("keeps a newer AskUserQuestion pending when a stale response is sent", async () => {
    const prompt = {
      type: "ask_user_question" as const,
      tid,
      tool_use_id: "first",
      questions: [],
      draft: [],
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

    await flush(() => {
      connection.onControlMessage({
        type: "server_status",
        protocol_fingerprint: PROTOCOL_FINGERPRINT,
        dev_mode: false,
        build_id: "",
        ui: {
          history: { initial_events: 50 },
          usage: { coloring: "pace", remaining: false },
          sidebar: { order: "oldest_first", sort: "creation" },
        },
        heic_conversion: { available: true },
        auth_enabled: false,
      });
    });
    expect(connection.requestHistory).toHaveBeenCalledExactlyOnceWith(
      tid,
      "",
      50,
      0,
    );
  });

  it("publishes one tasks map for 200 events and matches sequential reduction", async () => {
    const events: ReplayEvent[] = [];
    for (const operation of replayStream("claude", 42)) {
      if (operation.kind === "event") events.push(operation);
      if (events.length === 200) break;
    }
    const expected = events.reduce(reduceEvent, currentTask());
    const before = manager.tasks;
    const copies = new Set<unknown>([before]);

    // Preact can coalesce renders even if the updater copies the map for
    // every event. Follow copies of the publication map during the flush.
    const NativeMap = Map;
    vi.stubGlobal(
      "Map",
      new Proxy(NativeMap, {
        construct(target, args: unknown[], newTarget) {
          const map = Reflect.construct(target, args, newTarget) as Map<
            string,
            TaskState
          >;
          const source = args[0];
          if (copies.has(source)) copies.add(map);
          return map;
        },
      }),
    );
    try {
      await flush(() => {
        events.forEach(deliver);
      });
    } finally {
      globalThis.Map = NativeMap;
    }

    expect(currentTask()).toEqual(expected);
    expect(manager.tasks).not.toBe(before);
    expect(copies.has(manager.tasks)).toBe(true);
    expect(copies.size - 1).toBe(1);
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
      connection.onHistoryBoundaryReplaced(tid, replacement, user.seq);
      connection.onHistoryBoundaryReplaced(tid, deferred, nextUser.seq);
      deliver(nextUser);
    });

    const updated = replaceHistoryBoundary(before, replacement, user.seq);
    expect(currentTask()).toEqual(
      replaceHistoryBoundary(
        reduceEvent(updated, nextUser),
        deferred,
        nextUser.seq,
      ),
    );
    expect(currentTask().messages).toContainEqual(
      expect.objectContaining({ nonce, ackState: 2 }),
    );
  });

  it("keeps a task deleted after an event in the same flush", async () => {
    const { uuid } = currentTask();
    await flush(() => {
      connection.onTaskMessage(tid, {
        type: "item/started",
        item_type: "user_message",
        item_id: "before-control",
        content: [{ type: "text", text: "Before control message" }],
      });
      connection.onControlMessage({ type: "task_deleted", tid });
    });

    expect(manager.getByTid(tid)).toBeUndefined();
    expect(manager.tasks.has(uuid)).toBe(false);
  });

  it("keeps events on both sides of a title update in the same flush", async () => {
    await flush(() => {
      connection.onTaskMessage(tid, {
        type: "item/started",
        item_type: "user_message",
        item_id: "before-control",
        content: [{ type: "text", text: "Before control message" }],
      });
      connection.onControlMessage({
        type: "title_update",
        tid,
        title: "Renamed",
      });
      connection.onTaskMessage(tid, {
        type: "item/started",
        item_type: "user_message",
        item_id: "after-title",
        content: [{ type: "text", text: "After rename" }],
      });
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
      tid,
      total,
      window_start: 0,
      history_length: total,
      user_before_window: false,
    });
  }

  function endHistory() {
    connection.onControlMessage({ type: "task_history_end", tid });
  }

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
        tid,
        total: 1,
        window_start: 2,
        history_length: 3,
        user_before_window: true,
      });
      connection.onTaskMessage(tid, laterUser, 2);
      endHistory();
    });

    const before = currentTask();
    await flush(() => {
      connection.onHistoryBoundaryReplaced(
        tid,
        {
          ...olderUser,
          history_boundary: { kind: "user", anchor: "stale-anchor" },
        },
        1,
      );
    });
    expect(currentTask()).toBe(before);

    path = `/source/project/task/${tid}`;
    vi.stubGlobal("location", { pathname: path });
    await flush(() => {
      connection.onControlMessage({ type: "task_reload", tid, reason: "exit" });
    });
    await flush(() => {
      connection.onControlMessage({
        type: "task_history_start",
        tid,
        total: 2,
        window_start: 0,
        history_length: 3,
        user_before_window: false,
      });
      connection.onTaskMessage(tid, olderUser, 1);
      connection.onTaskMessage(tid, laterUser, 2);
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
      historyLoaded: true,
      everLoaded: true,
      historyTotal: undefined,
      historyReceived: undefined,
      preReloadDrafts: undefined,
      historyRequests: [],
      historyReplyStarted: false,
      inputDraft: undefined,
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
      connection.onUnconfirmedUserMessage(tid, event, nonce, undefined, true);
    });
    expect(currentTask().messages.at(-1)).toMatchObject({ nonce, ackState: 2 });

    await flush(() => {
      startHistory();
      connection.onUnconfirmedUserMessage(tid, event, nonce, undefined, true);
      endHistory();
    });
    expect(currentTask().messages.at(-1)).toMatchObject({ nonce, ackState: 2 });
  });

  it("publishes only history progress across five frames, then the full replay", async () => {
    await requestInitialHistory(3);
    await flush(startHistory);
    const start = currentTask();
    expect(start).toMatchObject({
      historyLoaded: false,
      historyTotal: replayEvents.length,
      historyReceived: 0,
    });
    const expected = completedHistory(replayEvents.reduce(reduceEvent, start));

    for (let offset = 0; offset < replayEvents.length; offset += 20) {
      const chunk = replayEvents.slice(offset, offset + 20);
      await flush(() => {
        chunk.forEach(deliver);
      });

      const progress = currentTask();
      expect(progress.historyReceived).toBe(offset + chunk.length);
      expect(progress.messages).toBe(start.messages);
      expect(progress.blocks).toBe(start.blocks);
      expect(progress.itemIdMap).toBe(start.itemIdMap);
    }

    await flush(endHistory);
    expect(currentTask()).toEqual(expected);
  });

  it("keeps the trace ID paired with the current suggestions", async () => {
    await flush(() => {
      connection.onControlMessage({
        type: "suggestions_update",
        tid,
        suggestions: ["First suggestion"],
        trace_id: "id-1",
      });
    });
    expect(currentTask().suggestions).toStrictEqual({
      items: ["First suggestion"],
      traceId: "id-1",
    });

    await flush(() => {
      connection.onControlMessage({
        type: "suggestions_update",
        tid,
        suggestions: ["Replacement suggestion"],
      });
    });
    expect(currentTask().suggestions).toStrictEqual({
      items: ["Replacement suggestion"],
      traceId: undefined,
    });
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
    expect(currentTask().messages).toBe(start.messages);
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
      deepFreeze(manager.tasks);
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
        expect(currentTask().messages).toBe(start.messages);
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
    const draft = [{ selectedOptions: [], other: true, customText: "" }];
    const snapshot = {
      type: "ask_user_question" as const,
      tid,
      tool_use_id: "ask",
      questions: [{ header: "Choice", question: "Choose", options: [] }],
      draft,
    };
    const update = {
      type: "ask_user_draft_updated" as const,
      tid,
      tool_use_id: "ask",
      old_draft: draft,
      new_draft: [{ ...draft[0]!, customText: "Remote" }],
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
      manager.editAskUserDraft(tid, "ask", [
        { ...draft[0]!, customText: "Local" },
      ]);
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
  };

  function permissionStage(stage: "answered" | "accepted"): ReplayEvent {
    return {
      kind: "event",
      event: { type: "item/permission", item_id: permissionToolId, stage },
      seq: 102,
      ts: 102,
    };
  }

  function renderSession() {
    const noop = () => {};
    return renderToString(
      h(OverlayProvider, {
        children: h(SessionView, {
          heicConversion: { available: false },
          getHeicConversion: () => ({ available: false }),
          task: currentTask(),
          connectionStatus: "connected",
          tasksLoading: false,
          isActive: true,
          onSend: noop,
          onInterrupt: noop,
          onKill: noop,
          onCloseStdin: noop,
          onResume: noop,
          onFork: noop,
          onUndo: noop,
          onUndoConfirm: noop,
          onUndoDismiss: noop,
          onClearInputDraft: noop,
          ordinaryDraftStore: manager.ordinaryDraftStore,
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
    const object = vi.spyOn(WriteBatch.prototype, "object");
    const close = vi.spyOn(WriteBatch.prototype, "close");
    try {
      await flush(() => {
        replayEvents.slice(0, 50).forEach(deliver);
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

  it("restores a locally withdrawn prompt when the confirmation is replayed", async () => {
    await publishServerStatus(3);
    const text = "Restore my queued prompt";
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
        tid,
        total: 3,
        window_start: 0,
        history_length: 3,
        user_before_window: false,
      });
    });
    await flush(() => {
      deliver(replayEvents[0]!);
    });
    await flush(() => {
      deliver(replayEvents[1]!);
      connection.onTaskMessage(
        tid,
        {
          type: "user_message/consumed",
          uuid: "queued-prompt",
          consumed_as: "cancelled",
          correlation_id: nonce,
        },
        0,
        1,
      );
    });

    expect(currentTask()).toMatchObject({
      historyLoaded: false,
      historyReceived: 3,
      inputDraft: text,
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
      inputDraft: text,
    });
  });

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
      connection.onUnconfirmedUserMessage(tid, user, "root-nonce");
      connection.onTaskMessage(
        tid,
        {
          ...user,
          uuid: "child-user",
          parent_tool_use_id: "child-scope",
          is_replay: true,
          is_sidechain: true,
        },
        1,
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
        connection.onTaskMessage(tid, first, 0);
        // The pipeline broadcasts status without a sequence and does not
        // include it in the stored bundle.
        connection.onTaskMessage(tid, {
          type: "session/status",
          status: "busy",
        });
        connection.onTaskMessage(tid, second, 1);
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
        connection.onTaskMessage(tid, first, 0);
        connection.onTaskMessage(tid, second, 1);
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
          connection.onTaskMessage(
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
          );
          connection.onTaskMessage(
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

    it("merges adjacent wire stderr even when an optimistic user row is inserted locally", async () => {
      await flush(() => {
        connection.onTaskMessage(
          tid,
          { type: "process/stderr", text: "first" },
          0,
        );
      });
      await act(() => {
        manager.send(currentTask().uuid, "local optimistic message");
      });
      await flush(() => {
        connection.onTaskMessage(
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
