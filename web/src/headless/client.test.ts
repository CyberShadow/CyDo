import { testTaskActionRefusals } from "../testFixtures/taskActionRefusals";
import {
  tasksListFixture,
  taskUpdateFixture,
} from "../test-support/taskSnapshots";
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import { PROTOCOL_FINGERPRINT } from "../generated/protocol";
import type { AgnosticEvent, ServerStatusMessage } from "../protocol";
import { makeTaskState } from "../types";
import { fixtureEventStream } from "../testing/isolatedEventFixtures";
import { hangTimeout } from "../test-support/hangTimeout";
import { HarnessClient } from "./client";

const sockets: MockWebSocket[] = [];

const matchingServerStatus: ServerStatusMessage = {
  type: "server_status",
  protocol_fingerprint: PROTOCOL_FINGERPRINT,
  build_id: "server-build",
  dev_mode: false,
  auth_enabled: false,
  ui: {
    config_editor: {
      enabled: false,
      config_path: "/config/config.yaml",
      workspace: "",
      project_path: "",
      files: [],
    },
    performance: {
      rendered_tasks: {
        target: 4,
        unrender_after_ms: 300_000,
        idle_delay_ms: 2_000,
      },
    },
    history: { initial_events: 1000 },
    usage: { coloring: "pace", remaining: false },
    sidebar: { order: "oldest_first", sort: "creation" },
  },
  heic_conversion: { available: true },
};

class MockWebSocket {
  static readonly OPEN = 1;
  readonly readyState = MockWebSocket.OPEN;
  readonly send = vi.fn<(data: string) => void>();
  onclose: (() => void) | null = null;
  onerror: (() => void) | null = null;
  onmessage: ((message: MessageEvent<string>) => void) | null = null;
  readonly close = vi.fn(() => this.onclose?.());

  constructor(readonly url: string) {
    sockets.push(this);
  }

  sentFrames(): unknown[] {
    return this.send.mock.calls.map(([data]) => JSON.parse(data) as unknown);
  }

  receive(frame: unknown) {
    this.onmessage?.(
      new MessageEvent("message", { data: JSON.stringify(frame) }),
    );
  }
}

function completeHandshake(socket: MockWebSocket) {
  socket.receive(matchingServerStatus);
  return socket;
}

beforeEach(() => {
  vi.stubGlobal("WebSocket", MockWebSocket);
  vi.useFakeTimers();
});

afterEach(() => {
  vi.useRealTimers();
  vi.unstubAllGlobals();
  sockets.length = 0;
});

it("sends undo requests with the browser's protocol fields", () => {
  const client = new HarnessClient();
  completeHandshake(sockets[0]!);

  client.undoTask(7, "line:4", true, true, false, undefined, "preview");
  client.undoTask(7, "line:4", false);
  client.undoTask(7, "line:4", false, true, false);
  client.undoTask(7, "line:4", false, true, true);
  client.undoTask(7, "line:4", false, false, true, "scope-3");

  expect(client.sentFrames).toEqual(sockets[0]!.sentFrames());

  expect(sockets[0]!.sentFrames()).toEqual([
    {
      type: "undo_task",
      tid: 7,
      anchor: "line:4",
      dry_run: true,
      correlation_id: "preview",
      revert_conversation: true,
      revert_files: false,
    },
    {
      type: "undo_task",
      tid: 7,
      anchor: "line:4",
      dry_run: false,
      revert_conversation: true,
      revert_files: true,
    },
    {
      type: "undo_task",
      tid: 7,
      anchor: "line:4",
      dry_run: false,
      revert_conversation: true,
      revert_files: false,
    },
    {
      type: "undo_task",
      tid: 7,
      anchor: "line:4",
      dry_run: false,
      revert_conversation: true,
      revert_files: true,
    },
    {
      type: "undo_task",
      tid: 7,
      anchor: "line:4",
      dry_run: false,
      revert_conversation: false,
      revert_files: true,
      expected_scope: "scope-3",
    },
  ]);
  client.close();
});

it("records one matching expected error and still rejects a duplicate", async () => {
  const client = new HarnessClient();
  const socket = completeHandshake(sockets[0]!);
  const error = { type: "error", tid: 7, message: "Undo scope changed" };
  const expected = client.expectServerError(error.tid, error.message);
  expect(() => {
    client.assertHealthy();
  }).toThrow("Expected server error was not received");

  socket.receive(error);
  await Promise.all([
    expect(expected).resolves.toEqual(error),
    vi.advanceTimersByTimeAsync(25),
  ]);
  expect(client.frames.at(-1)).toEqual(error);
  client.assertHealthy();

  socket.receive(error);
  expect(() => {
    client.assertHealthy();
  }).toThrow(error.message);
  client.close();
});

it("rejects an error for a different task while expecting a server error", async () => {
  const client = new HarnessClient();
  const socket = completeHandshake(sockets[0]!);
  const expected = client.expectServerError(7, "Undo scope changed");

  socket.receive({ type: "error", tid: 8, message: "Undo scope changed" });
  await Promise.all([
    expect(expected).rejects.toThrow('"tid":8'),
    vi.advanceTimersByTimeAsync(25),
  ]);
  expect(() => {
    client.assertHealthy();
  }).toThrow('"tid":8');
  client.close();
});

it("records original and patch events with their history sequences", () => {
  const client = new HarnessClient();
  const socket = completeHandshake(sockets[0]!);
  const event = {
    type: "item/started",
    item_id: "test-user",
    item_type: "user_message",
    content: [{ type: "text", text: "hello" }],
  } satisfies AgnosticEvent;
  const original = { tid: 7, seq: 3, event };
  const patch = {
    tid: 7,
    seq: 4,
    event: {
      type: "cydo/event_patch",
      boundary: { kind: "user", anchor: "line:2" },
      native_uuid_ambiguous: false,
    },
  } satisfies HarnessClient["frames"][number];
  const wirePatch = { ...patch, ts: 124, base: 3 };

  const wireOriginal = { ...original, ts: 123, base: null };
  const ack = {
    tid: 7,
    unconfirmedUserEvent: event,
    base: null,
    seq: 0,
    browser_nonce: "message-1",
    agent_acked: true,
  };
  const typed = { type: "title_update", tid: 8, title: "other", event };
  socket.receive(wireOriginal);
  socket.receive(ack);
  socket.receive(wirePatch);
  socket.receive(typed);

  expect(client.rawFrames).toEqual([
    matchingServerStatus,
    wireOriginal,
    ack,
    wirePatch,
    typed,
  ]);
  expect(client.frames).toEqual([matchingServerStatus, original, patch, typed]);
  client.close();
});

it("waits for a complete task list on the new socket", async () => {
  const client = new HarnessClient();
  const oldSocket = completeHandshake(sockets[0]!);
  oldSocket.receive(tasksListFixture([], true));
  await client.waitForTaskList();

  client.disconnect();
  expect(oldSocket.close).toHaveBeenCalledOnce();

  const completed = vi.fn();
  const reconnect = client.reconnect().then(completed);
  expect(sockets).toHaveLength(2);
  const newSocket = completeHandshake(sockets[1]!);
  expect(newSocket.url).toBe(
    oldSocket.url + "?catalog_epoch=test&catalog_rev=0",
  );

  newSocket.receive(tasksListFixture([], false));
  await vi.advanceTimersByTimeAsync(50);
  expect(completed).not.toHaveBeenCalled();

  oldSocket.receive(tasksListFixture([], true));
  oldSocket.onclose?.();
  oldSocket.onerror?.();
  await vi.advanceTimersByTimeAsync(50);
  expect(completed).not.toHaveBeenCalled();
  expect(client.frames).toHaveLength(4);

  newSocket.receive(tasksListFixture([], true));
  await vi.advanceTimersByTimeAsync(50);
  expect(completed).toHaveBeenCalledOnce();
  await reconnect;
});

it("discards old tasks and subscriptions while retaining frames and unknown diagnostics", async () => {
  const client = new HarnessClient();
  const oldSocket = completeHandshake(sockets[0]!);
  oldSocket.receive(tasksListFixture([], true));
  const taskCreated = {
    type: "task_created",
    tid: 2,
    action_refusals: testTaskActionRefusals,
  } as const;
  oldSocket.receive({
    type: "task_created",
    tid: 1,
    action_refusals: testTaskActionRefusals,
  });
  oldSocket.receive(taskCreated);
  const unknown = {
    tid: 1,
    seq: 0,
    row_base: null,
    event: {
      type: "agent/unrecognized",
      reason: "Unsupported event: vendor/old-connection",
    },
  } as const;
  oldSocket.receive(unknown);
  const oldFrames = [...client.frames];
  expect(oldSocket.sentFrames()).toEqual([
    { type: "request_history", tid: 1 },
    { type: "request_history", tid: 2 },
  ]);

  client.disconnect();
  const reconnect = client.reconnect();
  const newSocket = completeHandshake(sockets[1]!);
  newSocket.receive(tasksListFixture([], true));
  await vi.advanceTimersByTimeAsync(50);
  await reconnect;

  expect(client.tasks.size).toBe(0);
  expect(client.frames).toEqual([
    ...oldFrames,
    matchingServerStatus,
    tasksListFixture([], true),
  ]);
  expect(client.unknownAgentData()).toEqual([
    'Task 1: Unrecognized agent data: "Unsupported event: vendor/old-connection"',
  ]);

  newSocket.receive(taskCreated);
  expect(newSocket.sentFrames()).toEqual([{ type: "request_history", tid: 2 }]);
  const replayCompleted = vi.fn();
  const history = client.waitForHistory().then(replayCompleted);
  newSocket.receive({
    type: "task_history_start",
    outline: [],
    tid: 2,
    total: 1,
    window_start: 0,
    history_length: 1,
    user_before_window: false,
  });
  newSocket.receive({
    tid: 2,
    seq: 1,
    base: null,
    event: {
      type: "item/started",
      item_type: "user_message",
      item_id: "user-1",
      content: [{ type: "text", text: "Stored prompt" }],
    },
  });
  await vi.advanceTimersByTimeAsync(50);
  expect(replayCompleted).not.toHaveBeenCalled();

  newSocket.receive({ type: "task_history_end", tid: 2 });
  await vi.advanceTimersByTimeAsync(50);
  expect(replayCompleted).toHaveBeenCalledOnce();
  await history;
  expect(client.tasks.get(2)).toMatchObject({
    historyLoaded: true,
    messages: [{ type: "user", content: [{ text: "Stored prompt" }] }],
  });
});

it("replaces live messages with the empty replay", async () => {
  const client = new HarnessClient();
  const socket = completeHandshake(sockets[0]!);
  socket.receive({
    type: "task_created",
    tid: 1,
    action_refusals: testTaskActionRefusals,
  });
  socket.receive({
    type: "task_history_start",
    outline: [],
    tid: 1,
    total: 0,
    window_start: 0,
    history_length: 0,
    user_before_window: false,
  });
  socket.receive({ type: "task_history_end", tid: 1 });
  const event = {
    type: "item/started",
    item_type: "user_message",
    item_id: "live",
    content: [{ type: "text", text: "Live prompt" }],
    meta: [{ label: "Live label" }],
  } as const;
  socket.receive({
    tid: 1,
    base: null,
    event: { ...event, content: [...event.content] },
  });
  expect(client.tasks.get(1)?.messages).toMatchObject([
    { cydoMetas: [{ label: "Live label" }] },
  ]);
  const replay = client.reloadHistory(1);
  socket.receive({
    type: "task_history_start",
    outline: [],
    tid: 1,
    total: 0,
    window_start: 0,
    history_length: 0,
    user_before_window: false,
  });
  socket.receive({ type: "task_history_end", tid: 1 });
  await vi.advanceTimersByTimeAsync(25);
  await replay;
  expect(client.tasks.get(1)).toMatchObject({
    historyLoaded: true,
    messages: [],
  });
});

it("matches both the label and body of system user messages", () => {
  const client = new HarnessClient();
  const task = makeTaskState(1);
  task.messages = [
    {
      id: "system",
      type: "user",
      content: [{ type: "text", text: "body match" }],
      cydoMetas: [{ label: "label match" }],
    },
    {
      id: "plain",
      type: "user",
      content: [{ type: "text", text: "body match" }],
    },
  ];
  client.tasks.set(1, task);
  expect(client.systemMessages(1, "label match")).toEqual([task.messages[0]]);
  expect(client.systemMessages(1, "body match")).toEqual([task.messages[0]]);
});

it("polls again when an async predicate resolves to false", async () => {
  const client = new HarnessClient();
  const find = vi
    .fn<() => Promise<string | false>>()
    .mockResolvedValue("ready");
  find.mockResolvedValueOnce(false);

  const check = expect(client.waitFor("readiness", find)).resolves.toBe(
    "ready",
  );
  await Promise.all([check, vi.advanceTimersByTimeAsync(25)]);
  expect(find).toHaveBeenCalledTimes(2);
});

it("returns the value from a successful async predicate", async () => {
  const client = new HarnessClient();
  const find = vi.fn<() => Promise<number>>().mockResolvedValue(0);

  await expect(client.waitFor("count", find)).resolves.toBe(0);
  expect(find).toHaveBeenCalledOnce();
});

it("propagates an async predicate rejection without retrying", async () => {
  const client = new HarnessClient();
  const error = new Error("predicate failed");
  const find = vi.fn<() => Promise<string>>().mockResolvedValue("ready");
  find.mockRejectedValueOnce(error);

  const check = expect(client.waitFor("readiness", find)).rejects.toBe(error);
  await Promise.all([check, vi.advanceTimersByTimeAsync(50)]);
  expect(find).toHaveBeenCalledOnce();
});

it("calls a sync predicate immediately and polls on undefined and false", async () => {
  const client = new HarnessClient();
  const find = vi
    .fn<() => number | false | undefined>()
    .mockReturnValueOnce(undefined)
    .mockReturnValueOnce(false)
    .mockReturnValue(0);

  const check = expect(client.waitFor("count", find)).resolves.toBe(0);
  expect(find).toHaveBeenCalledOnce();
  await Promise.all([check, vi.advanceTimersByTimeAsync(50)]);
  expect(find).toHaveBeenCalledTimes(3);
});

it("rejects duplicate matches immediately, before another poll", async () => {
  const client = new HarnessClient();
  const find = vi.fn(() => ["a", "b"]).mockReturnValueOnce([]);
  const check = expect(client.waitForOne("elements", find)).rejects.toThrow(
    "Expected one match for elements, found 2",
  );
  await vi.advanceTimersByTimeAsync(25);
  await check;
  expect(find).toHaveBeenCalledTimes(2);
});

it("returns one match and times out on zero", async () => {
  const client = new HarnessClient();
  await expect(client.waitForOne("element", () => ["match"])).resolves.toBe(
    "match",
  );
  const check = expect(client.waitForOne("element", () => [])).rejects.toThrow(
    "Timed out waiting for element",
  );
  await vi.advanceTimersByTimeAsync(hangTimeout);
  await check;
});

it("returns the replay state even when a live message arrives before the next poll", async () => {
  const client = new HarnessClient();
  const socket = completeHandshake(sockets[0]!);
  const live = {
    type: "item/started",
    item_type: "user_message",
    item_id: "live-only",
    content: [{ type: "text", text: "Live prompt" }],
    meta: [{ label: "Live-only label" }],
  } as const;
  socket.receive(
    taskUpdateFixture({
      tid: 1,
      alive: false,
      resumable: true,
      agent_bound: true,
      isProcessing: false,
      child_count: 0,
      browse_only: false,
    }),
  );
  const replayed = client.reloadHistory(1);
  socket.receive({
    type: "task_history_start",
    outline: [],
    tid: 1,
    total: 0,
    window_start: 0,
    history_length: 0,
    user_before_window: false,
  });
  socket.receive({ type: "task_history_end", tid: 1 });
  socket.receive({
    tid: 1,
    base: null,
    event: { ...live, content: [...live.content] },
  });
  await vi.advanceTimersByTimeAsync(25);
  expect((await replayed).messages).toEqual([]);
  expect(client.tasks.get(1)?.messages).toMatchObject([
    { cydoMetas: [{ label: "Live-only label" }] },
  ]);
});

it("waits for the replay to end after a server-initiated task reload", async () => {
  const client = new HarnessClient();
  const socket = completeHandshake(sockets[0]!);
  socket.receive({
    type: "task_created",
    tid: 1,
    action_refusals: testTaskActionRefusals,
  });
  historyReply(socket, 1);
  await client.waitForHistory();

  socket.receive({ type: "task_reload", tid: 1, reason: "exit" });
  expect(socket.sentFrames()).toEqual([
    { type: "request_history", tid: 1 },
    { type: "request_history", tid: 1 },
  ]);
  expect(client.tasks.get(1)?.historyRequests).toEqual(["replace"]);
  expect(client.tasks.get(1)?.historyLoaded).toBe(false);
  const settled = vi.fn();
  const history = client.waitForHistory().then(settled);
  socket.receive({
    type: "task_history_start",
    outline: [],
    tid: 1,
    total: 0,
    window_start: 0,
    history_length: 0,
    user_before_window: false,
  });
  await vi.advanceTimersByTimeAsync(25);
  expect(settled).not.toHaveBeenCalled();

  socket.receive({ type: "task_history_end", tid: 1 });
  await vi.advanceTimersByTimeAsync(25);
  expect(settled).toHaveBeenCalledOnce();
  await history;
  expect(client.tasks.get(1)?.historyLoaded).toBe(true);
});

function startHistory(socket: MockWebSocket, tid: number, length: number) {
  socket.receive({
    type: "task_history_start",
    outline: [],
    tid,
    total: length,
    window_start: 0,
    history_length: length,
    epoch: "0123456789abcdef0123456789abcdef",
    generation: 1,
    user_before_window: false,
  });
}

function historyReply(socket: MockWebSocket, tid: number, ...rows: string[]) {
  startHistory(socket, tid, rows.length);
  const stamp = fixtureEventStream();
  for (const text of rows) {
    const [event, seq, , refs] = stamp({
      type: "item/started",
      item_type: "user_message",
      item_id: text,
      content: [{ type: "text", text }],
    });
    socket.receive({ tid, seq, event, base: refs?.base });
  }
  socket.receive({ type: "task_history_end", tid });
}

it("settles pushed focus history without sending a request", async () => {
  const tid = 7;
  const client = new HarnessClient({ focus: tid, focusHistory: true });
  const socket = completeHandshake(sockets[0]!);
  expect(new URL(socket.url).searchParams.get("focus")).toBe(String(tid));
  expect(new URL(socket.url).searchParams.get("focus_history")).toBe("1");
  socket.receive({
    ...tasksListFixture([{ tid, child_count: 0, status: "alive" }], false),
    history_tid: tid,
  });
  expect(client.tasks.get(tid)?.historyRequests).toEqual(["replace"]);
  const settled = vi.fn();
  const history = client.waitForHistory().then(settled);
  await vi.advanceTimersByTimeAsync(50);
  expect(settled).not.toHaveBeenCalled();

  historyReply(socket, tid, "Pushed prompt");
  await vi.advanceTimersByTimeAsync(50);
  expect(settled).toHaveBeenCalledOnce();
  await history;

  expect(socket.sentFrames()).toEqual([]);
  expect(client.tasks.get(tid)).toMatchObject({
    historyLoaded: true,
    historyRequests: [],
    messages: [{ type: "user", content: [{ text: "Pushed prompt" }] }],
  });
  client.close();
});

it("retries failed pushed focus history on explicit subscription", () => {
  const tid = 7;
  const client = new HarnessClient({ focus: tid, focusHistory: true });
  const socket = completeHandshake(sockets[0]!);
  const child = {
    tid,
    parent_tid: 1,
    child_count: 0,
    status: "alive",
  } as const;
  socket.receive({
    ...tasksListFixture([child], false),
    history_tid: tid,
  });
  socket.receive(taskUpdateFixture({ ...child, title: "Pending push" }));
  expect(socket.sentFrames()).toEqual([]);

  socket.receive({
    type: "error",
    operation: "request_history",
    tid,
    message: "Task history is unavailable",
  });
  expect(socket.sentFrames()).toEqual([]);

  socket.receive({
    type: "task_catalog_updated",
    catalog_rev: 2,
    draft_images_seq: 0,
    task: { ...child, title: "Renamed child" },
  });
  socket.receive({
    ...taskUpdateFixture({ ...child, title: "Renamed again" }),
    catalog_rev: 3,
  });
  expect(client.tasks.get(tid)?.title).toBe("Renamed again");
  expect(socket.sentFrames()).toEqual([]);

  socket.receive({ type: "task_reload", tid, reason: "exit" });
  expect(socket.sentFrames()).toEqual([]);

  client.subscribeHistory(tid);
  expect(socket.sentFrames()).toEqual([{ type: "request_history", tid }]);

  historyReply(socket, tid, "Retried prompt");
  client.subscribeHistory(tid);
  expect(socket.sentFrames()).toEqual([{ type: "request_history", tid }]);
  expect(client.tasks.get(tid)?.messages).toMatchObject([
    { type: "user", content: [{ text: "Retried prompt" }] },
  ]);
  client.assertHealthy();
  client.close();
});

it("automatically retries a failed explicit child request on its next update", () => {
  const tid = 7;
  const child = {
    tid,
    parent_tid: 1,
    child_count: 0,
    status: "alive",
  } as const;
  const client = new HarnessClient({ focus: 1 });
  const socket = completeHandshake(sockets[0]!);
  socket.receive(tasksListFixture([child], true));
  client.subscribeHistory(tid);
  expect(socket.sentFrames()).toEqual([{ type: "request_history", tid }]);

  socket.receive({
    type: "error",
    operation: "request_history",
    tid,
    message: "Task history is unavailable",
  });
  socket.receive(taskUpdateFixture({ ...child, title: "Renamed child" }));
  expect(socket.sentFrames()).toEqual([
    { type: "request_history", tid },
    { type: "request_history", tid },
  ]);
  historyReply(socket, tid, "Retried child prompt");
  expect(client.tasks.get(tid)?.messages).toMatchObject([
    { type: "user", content: [{ text: "Retried child prompt" }] },
  ]);
  client.assertHealthy();
  client.close();
});

it("fails on a focus replay without a push announcement or request", () => {
  const tid = 7;
  const client = new HarnessClient({ focus: tid });
  const socket = completeHandshake(sockets[0]!);
  expect(new URL(socket.url).searchParams.has("focus_history")).toBe(false);
  socket.receive(
    tasksListFixture([{ tid, child_count: 0, status: "alive" }], false),
  );

  startHistory(socket, tid, 0);

  expect(() => {
    client.assertHealthy();
  }).toThrow("Unexpected history start for tid 7");
  client.close();
});

it("returns the final replay when a task reload overlaps an explicit reload", async () => {
  const client = new HarnessClient();
  const socket = completeHandshake(sockets[0]!);
  socket.receive({
    type: "task_created",
    tid: 1,
    action_refusals: testTaskActionRefusals,
  });
  const explicit = client.reloadHistory(1);
  expect(socket.sentFrames()).toEqual([{ type: "request_history", tid: 1 }]);
  historyReply(socket, 1, "initial");
  await vi.advanceTimersByTimeAsync(25);
  expect(socket.sentFrames()).toEqual([
    { type: "request_history", tid: 1 },
    { type: "request_history", tid: 1 },
  ]);

  socket.receive({ type: "task_reload", tid: 1, reason: "exit" });
  historyReply(socket, 1, "first bundle");
  socket.receive({
    tid: 1,
    base: null,
    event: {
      type: "item/started",
      item_type: "user_message",
      item_id: "live row",
      content: [{ type: "text", text: "live row" }],
    },
  });
  historyReply(socket, 1, "final bundle");
  await Promise.all([
    expect(explicit).resolves.toMatchObject({
      messages: [{ type: "user", content: [{ text: "final bundle" }] }],
    }),
    vi.advanceTimersByTimeAsync(25),
  ]);
  expect(socket.sentFrames()).toEqual([
    { type: "request_history", tid: 1 },
    { type: "request_history", tid: 1 },
    { type: "request_history", tid: 1 },
  ]);
  client.assertHealthy();
});

it("captures an explicit reply that completes before a task reload arrives", async () => {
  const client = new HarnessClient();
  const socket = completeHandshake(sockets[0]!);
  socket.receive({
    type: "task_created",
    tid: 1,
    action_refusals: testTaskActionRefusals,
  });
  historyReply(socket, 1, "initial");
  const explicit = client.reloadHistory(1);

  historyReply(socket, 1, "pre-boundary");
  socket.receive({ type: "task_reload", tid: 1, reason: "exit" });
  await Promise.all([
    expect(explicit).resolves.toMatchObject({
      messages: [{ type: "user", content: [{ text: "pre-boundary" }] }],
    }),
    vi.advanceTimersByTimeAsync(25),
  ]);
  expect(socket.sentFrames()).toEqual([
    { type: "request_history", tid: 1 },
    { type: "request_history", tid: 1 },
    { type: "request_history", tid: 1 },
  ]);
  client.assertHealthy();
});

it("fails an explicit reload when the final overlapping reply is an error", async () => {
  const client = new HarnessClient();
  const socket = completeHandshake(sockets[0]!);
  socket.receive({
    type: "task_created",
    tid: 1,
    action_refusals: testTaskActionRefusals,
  });
  historyReply(socket, 1, "initial");
  const explicit = client.reloadHistory(1);

  socket.receive({ type: "task_reload", tid: 1, reason: "exit" });
  historyReply(socket, 1, "first bundle");
  socket.receive({
    type: "error",
    operation: "request_history",
    tid: 1,
    message: "Task history is unavailable",
  });
  await Promise.all([
    expect(explicit).rejects.toThrow("Task history is unavailable"),
    vi.advanceTimersByTimeAsync(25),
  ]);
});

it("settles after both overlapping history bundles without duplicating the final user row", async () => {
  const client = new HarnessClient();
  const socket = completeHandshake(sockets[0]!);
  socket.receive({
    type: "task_created",
    tid: 1,
    action_refusals: testTaskActionRefusals,
  });
  socket.receive({ type: "task_reload", tid: 1, reason: "exit" });
  expect(socket.sentFrames()).toHaveLength(2);

  const settled = vi.fn();
  const history = client.waitForHistory().then(settled);
  historyReply(socket, 1, "retained");
  await vi.advanceTimersByTimeAsync(25);
  expect(settled).not.toHaveBeenCalled();

  historyReply(socket, 1, "retained");
  await vi.advanceTimersByTimeAsync(25);
  expect(settled).toHaveBeenCalledOnce();
  await history;
  expect(client.tasks.get(1)?.messages).toMatchObject([
    { type: "user", content: [{ text: "retained" }] },
  ]);
  expect(client.tasks.get(1)?.historyRequests).toEqual([]);
});

it("rejects a deleted task’s pending reload while another task finishes replaying", async () => {
  const client = new HarnessClient();
  const socket = completeHandshake(sockets[0]!);
  socket.receive({
    type: "task_created",
    tid: 1,
    action_refusals: testTaskActionRefusals,
  });
  historyReply(socket, 1);
  await client.waitForHistory();

  const reload = client.reloadHistory(1);
  expect(socket.sentFrames()).toEqual([
    { type: "request_history", tid: 1 },
    { type: "request_history", tid: 1 },
  ]);
  socket.receive({
    type: "task_created",
    tid: 2,
    action_refusals: testTaskActionRefusals,
  });
  const drained = vi.fn();
  const history = client
    .waitForHistory()
    .then(drained, (error: unknown) => error);
  await vi.advanceTimersByTimeAsync(25);
  expect(drained).not.toHaveBeenCalled();

  socket.receive({ type: "task_deleted", catalog_rev: 1, tid: 1 });
  await Promise.all([
    expect(reload).rejects.toThrow(/task .*deleted/i),
    vi.advanceTimersByTimeAsync(100),
  ]);
  expect(client.tasks.has(1)).toBe(false);
  expect(drained).not.toHaveBeenCalled();

  socket.receive({
    type: "error",
    tid: 1,
    operation: "request_history",
    message: "Task history is unavailable",
  });
  historyReply(socket, 2, "surviving history");
  await vi.advanceTimersByTimeAsync(25);
  client.assertHealthy();
  expect(drained).toHaveBeenCalledOnce();
  expect(await history).toBeUndefined();
  expect(client.tasks.get(2)?.messages).toMatchObject([
    { type: "user", content: [{ text: "surviving history" }] },
  ]);
});

it.each(["queued", "started", "crossing"] as const)(
  "drains a deleted task’s %s history reply without changing task state",
  async (phase) => {
    const client = new HarnessClient();
    const socket = completeHandshake(sockets[0]!);
    socket.receive({
      type: "task_created",
      tid: 1,
      action_refusals: testTaskActionRefusals,
    });
    if (phase === "started") startHistory(socket, 1, 0);
    if (phase === "crossing")
      socket.receive({ type: "task_reload", tid: 1, reason: "exit" });
    socket.receive({
      type: "task_created",
      tid: 2,
      action_refusals: testTaskActionRefusals,
    });
    socket.receive({ type: "task_deleted", catalog_rev: 1, tid: 1 });

    const drained = vi.fn();
    const history = client
      .waitForHistory()
      .then(drained, (error: unknown) => error);
    historyReply(socket, 2, "surviving history");
    await vi.advanceTimersByTimeAsync(25);
    expect(drained).not.toHaveBeenCalled();

    const sendHistoryError = () => {
      socket.receive({
        type: "error",
        tid: 1,
        operation: "request_history",
        message: "Task history is unavailable",
      });
    };
    if (phase === "queued") {
      sendHistoryError();
    } else {
      if (phase === "crossing") startHistory(socket, 1, 0);
      socket.receive({ type: "task_history_end", tid: 1 });
      if (phase === "crossing") {
        await vi.advanceTimersByTimeAsync(25);
        expect(drained).not.toHaveBeenCalled();
        sendHistoryError();
      }
    }

    await vi.advanceTimersByTimeAsync(25);
    client.assertHealthy();
    expect(drained).toHaveBeenCalledOnce();
    expect(await history).toBeUndefined();
    expect([...client.tasks.keys()]).toEqual([2]);
    expect(client.tasks.get(2)?.messages).toMatchObject([
      { type: "user", content: [{ text: "surviving history" }] },
    ]);
  },
);

it("does not request history when an observed root task reloads", () => {
  const observer = new HarnessClient();
  const socket = completeHandshake(sockets[0]!);
  socket.receive(
    tasksListFixture(
      [
        {
          tid: 1,
          parent_tid: 0,
          alive: true,
          resumable: true,
          agent_bound: true,
          isProcessing: false,
          child_count: 0,
          browse_only: false,
        },
      ],
      true,
    ),
  );
  expect(observer.tasks.has(1)).toBe(true);
  socket.receive(
    taskUpdateFixture({
      tid: 1,
      parent_tid: 0,
      alive: false,
      resumable: true,
      agent_bound: true,
      isProcessing: false,
      child_count: 0,
      browse_only: false,
    }),
  );
  socket.receive({ type: "task_reload", tid: 1, reason: "exit" });

  observer.assertHealthy();
  expect(socket.sentFrames()).toEqual([]);
});

it("resets known inactive task history while preserving catalog state", () => {
  const client = new HarnessClient();
  const socket = completeHandshake(sockets[0]!);
  socket.receive(
    taskUpdateFixture({
      tid: 1,
      alive: true,
      resumable: false,
      agent_bound: false,
      isProcessing: true,
      child_count: 0,
      browse_only: false,
    }),
  );
  socket.receive({ type: "task_reload", tid: 1, reason: "exit" });
  expect(socket.sentFrames()).toEqual([]);
  expect(client.tasks.get(1)).toMatchObject({
    alive: true,
    isProcessing: true,
    historyLoaded: false,
  });
});

it("ignores a reload for an unknown task and rejects explicit requests for it", async () => {
  const client = new HarnessClient();
  const socket = completeHandshake(sockets[0]!);
  socket.receive({ type: "task_reload", tid: 5, reason: "exit" });
  client.assertHealthy();
  await expect(client.reloadHistory(5)).rejects.toThrow(
    "Cannot request history for unknown task 5",
  );
  expect(socket.sentFrames()).toEqual([]);
  expect(client.tasks.has(5)).toBe(false);
});

it.each(["removed attachment", "stale revision"] as const)(
  "handles a seal conflict caused by a %s",
  async (cause) => {
    const client = new HarnessClient();
    const socket = completeHandshake(sockets[0]!);
    const tid = 1;
    const task = makeTaskState(tid);
    const images = ["first.png", "second.png"].map((name) => ({
      id: crypto.randomUUID(),
      name,
      media_type: "image/png",
    }));
    task.draftRev = 3;
    task.serverDraftImages = { images, seq: 2 };
    client.tasks.set(tid, task);

    const text = "Describe both images";
    const imageIds = images.map(({ id }) => id);
    const itemId = client.sendMessage(
      tid,
      text,
      imageIds.map((id) => ({ type: "draft_image", id })),
    );
    const first = client.sentFrames[0]!;
    expect(first).toMatchObject({
      type: "seal_draft",
      base_rev: 3,
      item_id: itemId,
      text,
      image_ids: imageIds,
    });

    if (cause === "removed attachment") {
      socket.receive({
        type: "draft_images_updated",
        tid,
        draft_images: { images: [images[1]!], seq: 2 },
      });
    } else {
      socket.receive({
        type: "draft_updated",
        tid,
        rev: 4,
        op: "set",
        text: "New composer text",
      });
    }
    socket.receive({
      type: "task_write_result",
      tid,
      correlation_id: first.correlation_id,
      error: "draft_conflict",
    });
    await vi.advanceTimersByTimeAsync(25);

    if (cause === "removed attachment") {
      expect(socket.sentFrames()).toHaveLength(1);
      expect(() => {
        client.assertHealthy();
      }).toThrow(
        "An attachment was removed from the composer before the message could be sealed",
      );
    } else {
      const retry = client.sentFrames[1]!;
      expect(retry).toMatchObject({
        type: "seal_draft",
        tid,
        base_rev: 4,
        item_id: itemId,
        text,
        image_ids: imageIds,
        composer: "New composer text",
      });
      expect(retry.correlation_id).not.toBe(first.correlation_id);
      socket.receive({
        type: "task_write_result",
        tid,
        correlation_id: retry.correlation_id,
      });
      await vi.advanceTimersByTimeAsync(25);
      expect(socket.sentFrames()).toHaveLength(2);
      client.assertHealthy();
    }
  },
);

it("keeps the catalog key out of its raw frames before and after the handshake", () => {
  const key = { type: "catalog_key", key_id: "0123456789abcdef", key: "a2V5" };
  const client = new HarnessClient();
  sockets[0]!.receive(key);
  completeHandshake(sockets[0]!);
  sockets[0]!.receive(key);

  expect(client.rawFrames).toEqual([matchingServerStatus]);
});
