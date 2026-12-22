// @vitest-environment jsdom

import { h, render } from "preact";
import { act } from "preact/test-utils";
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import { testTaskActionRefusals } from "./testFixtures/taskActionRefusals";
import { PROTOCOL_FINGERPRINT } from "./generated/protocol";
import type { AgnosticEvent, ControlMessage } from "./protocol";
import {
  taskDetailsFixture,
  tasksListFixture,
  type TaskSnapshotFixture,
} from "./test-support/taskSnapshots";
import { useTaskManager, type TaskManager } from "./useSessionManager";

const tid = 42;
const otherTid = 43;
const initialEvents = 37;
const task = {
  tid,
  child_count: 0,
  status: "alive",
  alive: true,
  action_refusals: testTaskActionRefusals,
  workspace: "source",
  project_path: "/source-project",
} satisfies TaskSnapshotFixture;

const serverStatus = {
  type: "server_status",
  protocol_fingerprint: PROTOCOL_FINGERPRINT,
  build_id: "",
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
    history: { initial_events: initialEvents },
    usage: { coloring: "pace", remaining: false },
    sidebar: { order: "oldest_first", sort: "creation" },
  },
  heic_conversion: { available: false },
} satisfies ControlMessage;

const historyStart = {
  outline: [],
  epoch: "0123456789abcdef0123456789abcdef",
  generation: 1,
  type: "task_history_start",
  tid,
  total: 1,
  window_start: 0,
  history_length: 1,
  user_before_window: false,
} satisfies ControlMessage;

const sockets: MockWebSocket[] = [];

class MockWebSocket {
  static readonly OPEN = 1;
  readonly readyState = MockWebSocket.OPEN;
  readonly sent: Record<string, unknown>[] = [];
  onmessage!: (message: MessageEvent<string>) => void;
  onclose!: () => Promise<void>;
  readonly close = vi.fn();

  constructor(readonly url: string) {
    sockets.push(this);
  }

  send(data: string) {
    this.sent.push(JSON.parse(data) as Record<string, unknown>);
  }

  receive(
    frame:
      | ControlMessage
      | { tid: number; seq: number; base: number | null; event: AgnosticEvent },
  ) {
    this.onmessage(
      new MessageEvent("message", { data: JSON.stringify(frame) }),
    );
  }

  historyRequests() {
    return this.sent.filter(({ type }) => type === "request_history");
  }
}

const frames = new Map<number, FrameRequestCallback>();
const addToast = vi.fn();
let frameId = 0;
let root: HTMLDivElement;
let manager: TaskManager;

vi.mock("preact-iso", () => ({
  useLocation: () => ({ path: location.pathname, route: vi.fn() }),
}));

function Probe() {
  manager = useTaskManager(addToast);
  return null;
}

function route(selected: number) {
  history.replaceState(null, "", `/source/project/task/${selected}`);
}

function connect() {
  return act(() => {
    render(h(Probe, {}), root);
  });
}

function bootstrap(socket: MockWebSocket) {
  socket.receive(serverStatus);
  socket.receive({
    type: "workspaces_list",
    workspaces: [
      {
        name: "source",
        projects: [
          {
            name: "project",
            path: "/source-project",
            virtual: false,
            exists: true,
          },
        ],
        default_agent: "",
        default_task_type: "",
        discovery: "ready",
      },
    ],
  });
}

function pushPacket(socket: MockWebSocket, complete = false) {
  socket.receive({ ...tasksListFixture([task], complete), history_tid: tid });
}

function reply(socket: MockWebSocket, uuid: string) {
  socket.receive(taskDetailsFixture(task));
  replayHistoryBody(socket, uuid);
  socket.receive({ type: "task_history_end", tid });
}

function replayHistoryBody(socket: MockWebSocket, uuid: string) {
  socket.receive(historyStart);
  socket.receive({
    tid,
    seq: 0,
    base: null,
    event: {
      type: "item/started",
      item_type: "user_message",
      item_id: uuid,
      uuid,
      content: [{ type: "text", text: uuid }],
    },
  });
}

function advanceFrame() {
  const callbacks = [...frames.values()];
  frames.clear();
  for (const callback of callbacks) callback(0);
}

beforeEach(() => {
  route(tid);
  vi.spyOn(document, "hidden", "get").mockReturnValue(true);
  vi.stubGlobal("WebSocket", MockWebSocket);
  vi.stubGlobal("requestAnimationFrame", (callback: FrameRequestCallback) => {
    frames.set(++frameId, callback);
    return frameId;
  });
  vi.stubGlobal("cancelAnimationFrame", (id: number) => frames.delete(id));
  root = document.createElement("div");
  document.body.appendChild(root);
});

afterEach(async () => {
  await act(() => {
    render(null, root);
  });
  root.remove();
  addToast.mockClear();
  frames.clear();
  sockets.length = 0;
  vi.useRealTimers();
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
});

it.each(["visible", "hidden"] as const)(
  "registers the pushed replay before route effects in a %s tab",
  async (visibility) => {
    const visible = visibility === "visible";
    vi.spyOn(document, "hidden", "get").mockReturnValue(!visible);
    await connect();
    const socket = sockets[0]!;
    expect(new URL(socket.url).searchParams.get("focus")).toBe(String(tid));
    expect(new URL(socket.url).searchParams.get("focus_history")).toBe("1");

    await act(() => {
      bootstrap(socket);
      pushPacket(socket);
      if (visible) {
        // The socket has received the reply, but its two-frame pause holds it.
        reply(socket, "Pushed prompt");
        advanceFrame();
      }
      expect(manager.getByTid(tid)).toMatchObject({
        historyRequests: ["replace"],
        historyWindowRequest: initialEvents,
        detailsLoaded: false,
        historyLoaded: false,
      });
    });

    expect(socket.historyRequests()).toEqual([]);
    if (visible) {
      await act(advanceFrame); // Release the socket pause.
      expect(manager.getByTid(tid)?.historyLoaded).toBe(false);
      await act(advanceFrame); // Reduce the queued history frames.
    } else {
      await act(() => {
        socket.receive(tasksListFixture([], true));
      });
      expect(manager.getByTid(tid)?.historyLoaded).toBe(false);
      expect(socket.historyRequests()).toEqual([]);
      await act(() => {
        reply(socket, "Pushed prompt");
      });
    }

    expect(manager.getByTid(tid)).toMatchObject({
      detailsLoaded: true,
      historyLoaded: true,
      historyRequests: [],
      messages: [{ uuid: "Pushed prompt" }],
    });
    expect(socket.historyRequests()).toEqual([]);
    expect(addToast).not.toHaveBeenCalled();
  },
);

it("settles the push for the original focus after navigating to another task", async () => {
  await connect();
  const socket = sockets[0]!;
  expect(new URL(socket.url).searchParams.get("focus")).toBe(String(tid));

  route(otherTid);
  await connect();
  await act(() => {
    bootstrap(socket);
    pushPacket(socket);
    reply(socket, "Original focus");
  });
  expect(manager.getByTid(tid)).toMatchObject({
    historyLoaded: true,
    historyRequests: [],
    messages: [{ uuid: "Original focus" }],
  });
  expect(socket.historyRequests()).toEqual([]);

  await act(() => {
    socket.receive(tasksListFixture([{ ...task, tid: otherTid }], true));
  });
  expect(socket.historyRequests()).toEqual([
    {
      type: "request_history",
      tid: otherTid,
      workspace: "",
      max_events: initialEvents,
    },
  ]);
  expect(addToast).not.toHaveBeenCalled();
});

const historyRequest = {
  type: "request_history",
  tid,
  workspace: "",
  max_events: initialEvents,
};

function failHistory(socket: MockWebSocket) {
  socket.receive({
    type: "error",
    tid,
    operation: "request_history",
    message: "History is unavailable",
  });
}

it("preserves the reload request when the older pushed reply errors", async () => {
  vi.spyOn(console, "error").mockImplementation(() => {});
  await connect();
  const socket = sockets[0]!;
  await act(() => {
    bootstrap(socket);
    pushPacket(socket, true);
    socket.receive(taskDetailsFixture(task));
  });
  await act(() => {
    socket.receive({ type: "task_reload", tid, reason: "continuation" });
  });
  expect(socket.historyRequests()).toEqual([historyRequest]);
  await act(() => {
    failHistory(socket);
    socket.receive(taskDetailsFixture(task));
  });
  expect(socket.historyRequests()).toEqual([historyRequest]);
  await act(() => {
    reply(socket, "Replacement replay");
  });
  expect(manager.getByTid(tid)).toMatchObject({
    historyRequests: [],
    messages: [{ uuid: "Replacement replay" }],
  });
  expect(socket.historyRequests()).toEqual([historyRequest]);
});

it.each(["replay", "error"] as const)(
  "ignores a late pushed %s after the focus task is deleted",
  async (terminal) => {
    await connect();
    const socket = sockets[0]!;
    await act(() => {
      bootstrap(socket);
      pushPacket(socket);
    });
    await act(() => {
      socket.receive({ type: "task_deleted", tid, catalog_rev: 1 });
    });
    await act(() => {
      if (terminal === "replay") reply(socket, "Deleted history");
      else {
        socket.receive({
          type: "error",
          tid,
          operation: "request_history",
          message: "Deleted task",
        });
      }
    });
    expect(manager.getByTid(tid)).toBeUndefined();
    expect(manager.serverError).toBeNull();
    expect(socket.historyRequests()).toEqual([]);
    expect(addToast).not.toHaveBeenCalled();
  },
);

it("requests a fresh replay on reload and settles the two replies in order", async () => {
  await connect();
  const socket = sockets[0]!;
  await act(() => {
    bootstrap(socket);
    pushPacket(socket);
  });
  await act(() => {
    socket.receive({ type: "task_reload", tid, reason: "continuation" });
  });
  expect(socket.historyRequests()).toEqual([
    { type: "request_history", tid, workspace: "", max_events: initialEvents },
  ]);

  await act(() => {
    reply(socket, "Push reply");
  });
  expect(manager.getByTid(tid)).toMatchObject({
    historyRequests: ["replace"],
    messages: [{ uuid: "Push reply" }],
  });

  await act(() => {
    reply(socket, "Reload reply");
  });
  expect(manager.getByTid(tid)).toMatchObject({
    historyLoaded: true,
    historyRequests: [],
    messages: [{ uuid: "Reload reply" }],
  });
  expect(socket.historyRequests()).toHaveLength(1);
  expect(addToast).not.toHaveBeenCalled();
});

it.each([
  { status: "alive", workspace: "" },
  { status: "importable", workspace: "source" },
] as const)(
  "requests history once for a $status focus without a push announcement",
  async ({ status, workspace }) => {
    await connect();
    const socket = sockets[0]!;
    await act(() => {
      bootstrap(socket);
      socket.receive(
        tasksListFixture(
          [{ ...task, status, alive: status === "alive" }],
          false,
        ),
      );
    });
    await act(() => {
      socket.receive(tasksListFixture([], true));
    });
    expect(socket.historyRequests()).toEqual([
      { type: "request_history", tid, workspace, max_events: initialEvents },
    ]);
  },
);

it("rejects a push announcement naming a task absent from the packet", async () => {
  const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
  await connect();
  const socket = sockets[0]!;
  await act(() => {
    bootstrap(socket);
    socket.receive({
      ...tasksListFixture([{ ...task, tid: otherTid }], false),
      history_tid: tid,
    });
  });

  expect(warn).toHaveBeenCalledWith(
    expect.stringContaining("Failed to parse WebSocket message"),
    expect.any(Error),
  );
  expect(manager.getByTid(otherTid)).toBeUndefined();
  expect(socket.historyRequests()).toEqual([]);
});

it("registers a fresh push after reconnecting with an outstanding replay", async () => {
  vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
  vi.stubGlobal("fetch", vi.fn().mockResolvedValue({ status: 204, ok: true }));
  await connect();
  const first = sockets[0]!;
  await act(() => {
    bootstrap(first);
    pushPacket(first);
  });
  expect(manager.getByTid(tid)?.historyRequests).toEqual(["replace"]);
  expect(first.historyRequests()).toEqual([]);

  await act(() => first.onclose());
  expect(manager.getByTid(tid)).toBeUndefined();
  await act(async () => {
    await vi.advanceTimersByTimeAsync(2000);
  });
  const second = sockets[1]!;
  expect(new URL(second.url).searchParams.get("focus_history")).toBe("1");
  await act(() => {
    bootstrap(second);
    pushPacket(second);
  });
  expect(manager.getByTid(tid)?.historyRequests).toEqual(["replace"]);
  await act(() => {
    reply(second, "After reconnect");
  });

  expect(manager.getByTid(tid)).toMatchObject({
    historyLoaded: true,
    historyRequests: [],
    messages: [{ uuid: "After reconnect" }],
  });
  expect(second.historyRequests()).toEqual([]);
  expect(addToast).not.toHaveBeenCalled();
});

it("counts an early push error as the visit's initial attempt", async () => {
  vi.spyOn(console, "error").mockImplementation(() => {});
  await connect();
  const socket = sockets[0]!;
  await act(() => {
    bootstrap(socket);
    pushPacket(socket);
    failHistory(socket);
  });
  expect(manager.getByTid(tid)?.historyRequests).toEqual([]);
  expect(socket.historyRequests()).toEqual([]);

  route(otherTid);
  await connect();
  route(tid);
  await connect();
  expect(socket.historyRequests()).toEqual([historyRequest]);
});

it("requests history again for a fresh send after the push fails", async () => {
  vi.spyOn(console, "error").mockImplementation(() => {});
  await connect();
  const socket = sockets[0]!;
  await act(() => {
    bootstrap(socket);
    pushPacket(socket);
    socket.receive(taskDetailsFixture(task));
    failHistory(socket);
    socket.receive(tasksListFixture([], true));
  });
  expect(socket.historyRequests()).toEqual([]);
  await act(() => {
    expect(
      manager.send(manager.getByTid(tid)!.uuid, "Send after the push failed"),
    ).toBe(true);
  });
  expect(socket.historyRequests()).toEqual([historyRequest]);
});

it("resumes after the exit replay and displays the server's delivered prompt once", async () => {
  vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
  vi.stubGlobal("fetch", vi.fn().mockResolvedValue({ status: 204, ok: true }));
  await connect();
  const first = sockets[0]!;
  const queued = {
    id: "sealed-item",
    state: "queued",
    text: "Queued prompt",
    images: [],
  } as const;

  await act(() => {
    bootstrap(first);
    pushPacket(first, true);
    reply(first, "Initial prompt");
    first.receive({
      type: "draft_updated",
      tid,
      rev: 1,
      op: "seal",
      text: "",
      outbox: [{ ...queued, images: [] }],
    });
  });
  expect(manager.getByTid(tid)).toMatchObject({
    messages: [{ uuid: "Initial prompt" }],
    outbox: [queued],
  });
  expect(first.historyRequests()).toEqual([]);

  await act(() => {
    first.receive({ type: "task_reload", tid, reason: "exit" });
    reply(first, "Initial prompt");
  });
  expect(first.historyRequests()).toEqual([historyRequest]);
  const checkpoint = manager.getByTid(tid)?.historyCheckpoint;
  expect(checkpoint).toBeDefined();

  await act(() => first.onclose());
  await act(async () => {
    await vi.advanceTimersByTimeAsync(2000);
  });
  const second = sockets[1]!;
  expect(new URL(second.url).searchParams.has("focus_history")).toBe(false);
  await act(() => {
    bootstrap(second);
    second.receive(tasksListFixture([{ ...task, draft_rev: 1 }], false));
    second.receive(tasksListFixture([], true));
  });
  expect(second.historyRequests()).toEqual([
    { ...historyRequest, resume: checkpoint },
  ]);
  await act(() => {
    second.receive(taskDetailsFixture(task));
    second.receive({
      type: "task_history_resume",
      tid,
      epoch: historyStart.epoch,
      generation: historyStart.generation,
      from_length: 1,
      history_length: 2,
      outline: [],
    });
    second.receive({
      tid,
      seq: 1,
      base: null,
      event: {
        type: "item/started",
        item_type: "user_message",
        item_id: queued.id,
        uuid: queued.id,
        content: [{ type: "text", text: queued.text }],
      },
    });
    second.receive({ type: "task_history_end", tid });
  });
  expect(
    manager.getByTid(tid)?.messages.map((message) => message.uuid),
  ).toEqual(["Initial prompt", queued.id]);
  expect(
    [...first.sent, ...second.sent].filter(
      ({ type }) => type === "message" || type === "seal_draft",
    ),
  ).toEqual([]);
});
