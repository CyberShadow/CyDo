import { describe, expect, it } from "vitest";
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
  callback: () => void;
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
  };
}

function startWorker() {
  const sockets: MockWebSocket[] = [];
  const notifications: MockNotification[] = [];
  const timers: ScheduledTimer[] = [];
  const scope: WorkerScope = {};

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

  const schedule = (callback: () => void, delay: number) => {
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
    makeWorkerCode("http://notifications.test"),
  ) as (
    self: WorkerScope,
    WebSocket: typeof MockWebSocket,
    Notification: typeof MockNotification,
    TextDecoder: typeof globalThis.TextDecoder,
    setTimeout: (callback: () => void, delay: number) => number,
  ) => void;

  evaluate(scope, MockWebSocket, MockNotification, TextDecoder, schedule);

  return {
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
      timer.callback();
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

    socket.emitBinaryJson({ type: "attention_snapshot", tids: [1] });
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

    socket.emitJson({ type: "attention_snapshot", tids: [] });
    expect(worker.notifications).toHaveLength(0);

    socket.emitJson(taskAttention(1, true));
    expect(worker.notifications).toHaveLength(1);
  });

  it("closes old notifications and establishes a fresh suppressed baseline after reconnect", () => {
    const worker = startWorker();
    const firstSocket = worker.socket(0);
    firstSocket.open();

    firstSocket.emitJson({ type: "attention_snapshot", tids: [] });
    firstSocket.emitJson(taskAttention(301, true));
    expect(worker.notifications).toHaveLength(1);
    const oldNotification = worker.notifications[0]!;

    firstSocket.emitClose();
    expect(worker.timers).toHaveLength(1);
    expect(worker.timers[0]!.delay).toBe(3000);
    worker.runNextTimer();

    expect(worker.sockets).toHaveLength(2);
    const secondSocket = worker.socket(1);
    secondSocket.open();
    expect(oldNotification.closeCalls).toBe(1);

    secondSocket.emitJson({ type: "attention_snapshot", tids: [302] });
    secondSocket.emitJson(taskAttention(302, true));
    expect(worker.notifications).toHaveLength(1);

    secondSocket.emitJson(taskAttention(301, true));
    expect(worker.notifications).toHaveLength(2);

    secondSocket.emitJson(taskAttention(302, false));
    secondSocket.emitJson(taskAttention(302, true));
    expect(worker.notifications).toHaveLength(3);
  });

  it("suppresses live attention while a connected tab is focused", () => {
    const worker = startWorker();
    const port = worker.port();
    const socket = worker.socket(0);
    expect(port.starts).toBe(1);
    socket.open();

    socket.emitJson({ type: "attention_snapshot", tids: [] });
    port.emit({ type: "tab-state", hasFocus: true });
    socket.emitJson(taskAttention(401, true));
    expect(worker.notifications).toHaveLength(0);

    port.emit({ type: "tab-state", hasFocus: false });
    socket.emitJson(taskAttention(401, false));
    socket.emitJson(taskAttention(401, true));
    expect(worker.notifications).toHaveLength(1);
  });
});
