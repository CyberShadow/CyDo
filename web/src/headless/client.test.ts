import { afterEach, beforeEach, expect, it, vi } from "vitest";
import type { AgnosticEvent, ControlMessage } from "../protocol";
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
