import { afterEach, beforeEach, expect, it, vi } from "vitest";
import type { AgnosticEvent, ControlMessage } from "../protocol";
import { makeTaskState, type Block } from "../types";
import { HarnessClient } from "./client";

const sockets: MockWebSocket[] = [];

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

  receive(
    frame: ControlMessage | { tid: number; seq?: number; event: AgnosticEvent },
  ) {
    this.onmessage?.(
      new MessageEvent("message", { data: JSON.stringify(frame) }),
    );
  }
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

it("waits for a complete task list on the new socket", async () => {
  const client = new HarnessClient();
  const oldSocket = sockets[0]!;
  oldSocket.receive({ type: "tasks_list", tasks: [], complete: true });
  await client.waitForTaskList();

  client.disconnect();
  expect(oldSocket.close).toHaveBeenCalledOnce();

  const completed = vi.fn();
  const reconnect = client.reconnect().then(completed);
  expect(sockets).toHaveLength(2);
  const newSocket = sockets[1]!;
  expect(newSocket.url).toBe(oldSocket.url);

  newSocket.receive({ type: "tasks_list", tasks: [], complete: false });
  await vi.advanceTimersByTimeAsync(50);
  expect(completed).not.toHaveBeenCalled();

  oldSocket.receive({ type: "tasks_list", tasks: [], complete: true });
  oldSocket.onclose?.();
  oldSocket.onerror?.();
  await vi.advanceTimersByTimeAsync(50);
  expect(completed).not.toHaveBeenCalled();
  expect(client.frames).toHaveLength(2);

  newSocket.receive({ type: "tasks_list", tasks: [], complete: true });
  await vi.advanceTimersByTimeAsync(50);
  expect(completed).toHaveBeenCalledOnce();
  await reconnect;
});

it("discards old tasks and subscriptions while retaining frames and unknown diagnostics", async () => {
  const client = new HarnessClient();
  const oldSocket = sockets[0]!;
  oldSocket.receive({ type: "tasks_list", tasks: [], complete: true });
  const taskCreated = { type: "task_created", tid: 2 } as const;
  oldSocket.receive({ type: "task_created", tid: 1 });
  oldSocket.receive(taskCreated);
  const unknown = {
    tid: 1,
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
  const newSocket = sockets[1]!;
  newSocket.receive({ type: "tasks_list", tasks: [], complete: true });
  await vi.advanceTimersByTimeAsync(50);
  await reconnect;

  expect(client.tasks.size).toBe(0);
  expect(client.frames).toEqual([
    ...oldFrames,
    { type: "tasks_list", tasks: [], complete: true },
  ]);
  expect(client.unknownAgentData()).toEqual([
    'Task 1: Unrecognized agent data: "Unsupported event: vendor/old-connection"',
  ]);

  newSocket.receive(taskCreated);
  expect(newSocket.sentFrames()).toEqual([{ type: "request_history", tid: 2 }]);
  const replayCompleted = vi.fn();
  const history = client.waitForHistory().then(replayCompleted);
  newSocket.receive({ type: "task_history_start", tid: 2, total: 1 });
  newSocket.receive({
    tid: 2,
    seq: 1,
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
  const socket = sockets[0]!;
  socket.receive({ type: "task_created", tid: 1 });
  socket.receive({ type: "task_history_start", tid: 1, total: 0 });
  socket.receive({ type: "task_history_end", tid: 1 });
  const event = {
    type: "item/started",
    item_type: "user_message",
    item_id: "live",
    content: [{ type: "text", text: "Live prompt" }],
    meta: { label: "Live label" },
  } as const;
  socket.receive({ tid: 1, event: { ...event, content: [...event.content] } });
  expect(client.tasks.get(1)?.messages).toMatchObject([
    { cydoMeta: { label: "Live label" } },
  ]);
  const replay = client.reloadHistory(1);
  socket.receive({ type: "task_history_start", tid: 1, total: 0 });
  socket.receive({ type: "task_history_end", tid: 1 });
  await vi.advanceTimersByTimeAsync(25);
  await replay;
  expect(client.tasks.get(1)).toMatchObject({
    historyLoaded: true,
    messages: [],
  });
});

it("mirrors top-level assistant text and counts nested assistant messages", () => {
  const client = new HarnessClient();
  const task = makeTaskState(1);
  const blocks: Block[] = [
    {
      itemId: "a",
      type: "text",
      text: "visible text",
      completed: true,
      creationOrder: 0,
    },
    {
      itemId: "b",
      type: "command_output",
      text: "visible output",
      completed: true,
      creationOrder: 1,
    },
    {
      itemId: "c",
      type: "text",
      text: "nested text",
      completed: true,
      creationOrder: 2,
    },
  ];
  for (const block of blocks) task.blocks.set(block.itemId, block);
  task.messages = [
    { id: "outer", type: "assistant", content: [], blockIds: ["a", "b"] },
    {
      id: "inner",
      type: "assistant",
      content: [],
      blockIds: ["c"],
      parentToolUseId: "tool",
    },
  ];
  client.tasks.set(1, task);
  expect(client.assistantTexts(1)).toEqual(["visible text", "visible output"]);
  expect(client.assistantMessageCount(1)).toBe(2);
});

it("matches both the label and body of system user messages", () => {
  const client = new HarnessClient();
  const task = makeTaskState(1);
  task.messages = [
    {
      id: "system",
      type: "user",
      content: [{ type: "text", text: "body match" }],
      cydoMeta: { label: "label match" },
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
  const check = expect(
    client.waitForOne("element", () => [], 50),
  ).rejects.toThrow("Timed out waiting for element");
  await vi.advanceTimersByTimeAsync(50);
  await check;
});

it("returns the replay state even when a live message arrives before the next poll", async () => {
  const client = new HarnessClient();
  const socket = sockets[0]!;
  const live = {
    type: "item/started",
    item_type: "user_message",
    item_id: "live-only",
    content: [{ type: "text", text: "Live prompt" }],
    meta: { label: "Live-only label" },
  } as const;
  const replayed = client.reloadHistory(1);
  socket.receive({ type: "task_history_start", tid: 1, total: 0 });
  socket.receive({ type: "task_history_end", tid: 1 });
  socket.receive({ tid: 1, event: { ...live, content: [...live.content] } });
  await vi.advanceTimersByTimeAsync(25);
  expect((await replayed).messages).toEqual([]);
  expect(client.tasks.get(1)?.messages).toMatchObject([
    { cydoMeta: { label: "Live-only label" } },
  ]);
});
