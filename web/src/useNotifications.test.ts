import { describe, expect, it, vi } from "vitest";
import { makeWorkerCode } from "./useNotifications";

type WorkerScope = {
  onconnect?: (event: { ports: unknown[] }) => void;
};

type WorkerNotificationOptions = {
  body?: string;
  tag?: string;
  icon?: string;
};

type ScheduledTimer = {
  callback: () => Promise<void>;
  delay: number;
};

function taskAttention(
  tid: number,
  needsAttention: boolean,
  title = `Task ${tid}`,
  notificationBody = `Body ${tid}`,
) {
  return {
    type: "task_attention",
    tid,
    needsAttention,
    title,
    notificationBody,
    project: { workspace: "local", name: "project" },
  };
}

function attentionSnapshot(tids: number[]) {
  return {
    type: "attention_snapshot",
    protocol_fingerprint: "test",
    tasks: tids.map((tid) => ({
      tid,
      title: `Task ${tid}`,
      notificationBody: `Body ${tid}`,
      project: { workspace: "local", name: "project" },
    })),
  };
}

function startWorker() {
  const sockets: MockWebSocket[] = [];
  const notifications: MockNotification[] = [];
  const timers: ScheduledTimer[] = [];
  const scope: WorkerScope = {};
  const fetchStatus = vi.fn().mockResolvedValue({ status: 204, ok: true });

  class MockWebSocket {
    binaryType = "";
    onopen: (() => void) | null = null;
    onclose: (() => void) | null = null;
    onerror: (() => void) | null = null;
    onmessage: ((event: { data: unknown }) => void) | null = null;
    closeCalls = 0;

    constructor(readonly url: string) {
      sockets.push(this);
    }

    open() {
      if (!this.onopen) throw new Error("WebSocket did not install onopen");
      this.onopen();
    }

    close() {
      this.closeCalls += 1;
    }

    emitClose() {
      if (!this.onclose) throw new Error("WebSocket did not install onclose");
      this.onclose();
    }

    emitJson(raw: unknown) {
      this.emitMessage(JSON.stringify(raw));
    }

    emitBinaryJson(raw: unknown) {
      this.emitMessage(new TextEncoder().encode(JSON.stringify(raw)));
    }

    private emitMessage(data: unknown) {
      if (!this.onmessage)
        throw new Error("WebSocket did not install onmessage");
      this.onmessage({ data });
    }
  }

  class MockNotification {
    closeCalls = 0;

    constructor(
      readonly title: string,
      readonly options: WorkerNotificationOptions,
    ) {
      notifications.push(this);
    }

    close() {
      this.closeCalls += 1;
    }
  }

  class MockPort {
    onmessage: ((event: { data: unknown }) => void) | null = null;
    starts = 0;

    start() {
      this.starts += 1;
    }

    emit(data: unknown) {
      if (!this.onmessage) throw new Error("Port did not install onmessage");
      this.onmessage({ data });
    }
  }

  const schedule = (callback: () => Promise<void>, delay: number) => {
    timers.push({ callback, delay });
    return timers.length;
  };
  // eslint-disable-next-line @typescript-eslint/no-implied-eval -- execute the generated worker source with injected test doubles
  const evaluate = new Function(
    "self",
    "WebSocket",
    "Notification",
    "TextDecoder",
    "setTimeout",
    "fetch",
    makeWorkerCode("http://notifications.test"),
  ) as (
    self: WorkerScope,
    WebSocket: typeof MockWebSocket,
    Notification: typeof MockNotification,
    TextDecoder: typeof globalThis.TextDecoder,
    setTimeout: (callback: () => Promise<void>, delay: number) => number,
    fetch: typeof fetchStatus,
  ) => void;

  evaluate(
    scope,
    MockWebSocket,
    MockNotification,
    TextDecoder,
    schedule,
    fetchStatus,
  );

  return {
    fetchStatus,
    notifications,
    sockets,
    timers,
    port() {
      const port = new MockPort();
      if (!scope.onconnect) throw new Error("Worker did not install onconnect");
      scope.onconnect({ ports: [port] });
      return port;
    },
    socket(index: number) {
      const socket = sockets[index];
      if (!socket) throw new Error(`No WebSocket at index ${index}`);
      return socket;
    },
    runNextTimer() {
      const timer = timers.shift();
      if (!timer) throw new Error("No reconnect timer is pending");
      return timer.callback();
    },
  };
}

describe("notification SharedWorker attention feed", () => {
  it("uses the attention endpoint and suppresses tasks already in the snapshot", () => {
    const worker = startWorker();
    const socket = worker.socket(0);

    expect(socket.url).toBe("ws://notifications.test/_/ws?feed=attention");
    expect(socket.binaryType).toBe("arraybuffer");
    socket.open();

    socket.emitBinaryJson(attentionSnapshot([1]));
    expect(worker.notifications).toHaveLength(0);

    socket.emitJson(taskAttention(1, true));
    expect(worker.notifications).toHaveLength(0);

    socket.emitJson(taskAttention(2, true, "Needs response", "Please reply"));
    expect(worker.notifications).toHaveLength(1);
    expect(worker.notifications[0]).toMatchObject({
      title: "Needs response",
      options: {
        body: "Please reply",
        tag: "cydo-2",
        icon: "http://notifications.test/icon-192.png",
      },
    });

    socket.emitJson(taskAttention(2, true));
    expect(worker.notifications).toHaveLength(1);

    socket.emitJson(taskAttention(2, false));
    expect(worker.notifications[0]!.closeCalls).toBe(1);

    socket.emitJson(taskAttention(2, false));
    expect(worker.notifications[0]!.closeCalls).toBe(1);
  });

  it("handles live updates after an empty snapshot", () => {
    const worker = startWorker();
    const socket = worker.socket(0);
    socket.open();

    socket.emitJson(attentionSnapshot([]));
    expect(worker.notifications).toHaveLength(0);

    socket.emitJson(taskAttention(1, true));
    expect(worker.notifications).toHaveLength(1);
  });

  it("closes old notifications and establishes a fresh suppressed baseline after reconnect", async () => {
    const worker = startWorker();
    const firstSocket = worker.socket(0);
    firstSocket.open();

    firstSocket.emitJson(attentionSnapshot([]));
    firstSocket.emitJson(taskAttention(301, true));
    expect(worker.notifications).toHaveLength(1);
    const oldNotification = worker.notifications[0]!;

    firstSocket.emitClose();
    expect(worker.timers).toHaveLength(1);
    expect(worker.timers[0]!.delay).toBe(1000);
    expect(worker.fetchStatus).not.toHaveBeenCalled();
    await worker.runNextTimer();
    expect(worker.fetchStatus).toHaveBeenCalledExactlyOnceWith(
      "http://notifications.test/_/auth/status",
      { cache: "no-store" },
    );

    expect(worker.sockets).toHaveLength(2);
    const secondSocket = worker.socket(1);
    secondSocket.open();
    expect(oldNotification.closeCalls).toBe(1);

    secondSocket.emitJson(attentionSnapshot([302]));
    secondSocket.emitJson(taskAttention(302, true));
    expect(worker.notifications).toHaveLength(1);

    secondSocket.emitJson(taskAttention(301, true));
    expect(worker.notifications).toHaveLength(2);

    secondSocket.emitJson(taskAttention(302, false));
    secondSocket.emitJson(taskAttention(302, true));
    expect(worker.notifications).toHaveLength(3);
  });

  it("backs off failed HTTP probes until a response allows reconnecting", async () => {
    const worker = startWorker();
    worker.fetchStatus
      .mockRejectedValueOnce(new TypeError("offline"))
      .mockResolvedValue({ status: 502, ok: false });
    worker.socket(0).emitClose();

    for (const delay of [1000, 2000, 4000, 8000, 10_000]) {
      expect(worker.timers.map((timer) => timer.delay)).toEqual([delay]);
      await worker.runNextTimer();
      expect(worker.sockets).toHaveLength(1);
    }

    expect(worker.timers.map((timer) => timer.delay)).toEqual([10_000]);
    worker.fetchStatus.mockResolvedValueOnce({ status: 204, ok: true });
    await worker.runNextTimer();
    expect(worker.sockets).toHaveLength(2);
    expect(worker.timers).toHaveLength(0);

    const socket = worker.socket(1);
    socket.open();
    socket.emitClose();
    expect(worker.timers.map((timer) => timer.delay)).toEqual([10_000]);
    worker.fetchStatus.mockResolvedValueOnce({ status: 204, ok: true });
    await worker.runNextTimer();

    const freshSocket = worker.socket(2);
    freshSocket.open();
    freshSocket.emitJson(attentionSnapshot([]));
    freshSocket.emitClose();
    expect(worker.timers.map((timer) => timer.delay)).toEqual([1000]);
  });

  it("stops reconnecting once the session ends", async () => {
    const worker = startWorker();
    worker.fetchStatus.mockResolvedValueOnce({ status: 401, ok: false });
    worker.socket(0).emitClose();

    await worker.runNextTimer();
    expect(worker.sockets).toHaveLength(1);
    expect(worker.timers).toHaveLength(0);
  });

  it("suppresses live attention while a connected tab is focused", () => {
    const worker = startWorker();
    const port = worker.port();
    const socket = worker.socket(0);
    expect(port.starts).toBe(1);
    socket.open();

    socket.emitJson(attentionSnapshot([]));
    port.emit({ type: "tab-state", hasFocus: true });
    socket.emitJson(taskAttention(401, true));
    expect(worker.notifications).toHaveLength(0);

    port.emit({ type: "tab-state", hasFocus: false });
    socket.emitJson(taskAttention(401, false));
    socket.emitJson(taskAttention(401, true));
    expect(worker.notifications).toHaveLength(1);
  });
});
