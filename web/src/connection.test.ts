import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { Connection, type ConnectionWait } from "./connection";
import {
  PROTOCOL_FINGERPRINT,
  type AgentUsageMessage,
  type ServerStatusMessage,
} from "./generated/protocol";

class MockWebSocket {
  static CONNECTING = 0;
  static OPEN = 1;
  static CLOSED = 3;
  static instances: MockWebSocket[] = [];

  binaryType: BinaryType = "blob";
  readyState = MockWebSocket.OPEN;
  onopen: ((this: WebSocket, ev: Event) => unknown) | null = null;
  onclose: ((this: WebSocket, ev: CloseEvent) => unknown) | null = null;
  onerror: ((this: WebSocket, ev: Event) => unknown) | null = null;
  onmessage: ((this: WebSocket, ev: MessageEvent) => unknown) | null = null;
  readonly send = vi.fn();
  readonly close = vi.fn();

  constructor(readonly url: string) {
    MockWebSocket.instances.push(this);
  }

  emitMessage(data: string | ArrayBuffer) {
    this.onmessage?.call(
      this as unknown as WebSocket,
      {
        data,
      } as MessageEvent,
    );
  }

  emitOpen() {
    this.readyState = MockWebSocket.OPEN;
    this.onopen?.call(this as unknown as WebSocket, new Event("open"));
  }

  emitClose() {
    this.readyState = MockWebSocket.CLOSED;
    return this.onclose?.call(this as unknown as WebSocket, {} as CloseEvent);
  }

  emitError() {
    this.onerror?.call(this as unknown as WebSocket, {} as Event);
  }
}

class AnimationFrameController {
  private nextId = 0;
  private frames = new Map<
    number,
    { callback: FrameRequestCallback; cancelled: boolean }
  >();
  readonly cancelled: number[] = [];

  reset() {
    this.nextId = 0;
    this.frames.clear();
    this.cancelled.length = 0;
  }

  request = (callback: FrameRequestCallback) => {
    const id = ++this.nextId;
    this.frames.set(id, { callback, cancelled: false });
    return id;
  };

  cancel = (id: number) => {
    const frame = this.frames.get(id);
    if (!frame) return;
    frame.cancelled = true;
    this.cancelled.push(id);
  };

  pendingIds() {
    return [...this.frames]
      .filter(([, frame]) => !frame.cancelled)
      .map(([id]) => id);
  }

  runNext() {
    const id = this.pendingIds()[0];
    if (id === undefined) throw new Error("No animation frame is pending");
    this.run(id);
    return id;
  }

  run(id: number, allowCancelled = false) {
    const frame = this.frames.get(id);
    if (!frame) throw new Error(`Unknown animation frame ${id}`);
    this.frames.delete(id);
    if (!frame.cancelled || allowCancelled) frame.callback(0);
  }
}

const animationFrames = new AnimationFrameController();
const visibilityListeners = new Set<EventListener>();
let pageHidden = false;

function setPageHidden(hidden: boolean) {
  pageHidden = hidden;
}

function emitVisibilityChange() {
  for (const listener of [...visibilityListeners])
    listener({ type: "visibilitychange" } as Event);
}

function tasksList(complete: unknown, tasks: unknown = []) {
  return JSON.stringify({
    type: "tasks_list",
    complete,
    ...(complete === true ? { catalog_rev: 0, catalog_epoch: "test" } : {}),
    draft_images_seq: 0,
    tasks,
  });
}

function taskEvent(tid: number) {
  return JSON.stringify({
    tid,
    seq: 0,
    row_base: null,
    event: { type: "turn/stop" },
  });
}

const matchingServerStatus = {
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
} satisfies ServerStatusMessage;

function completeHandshake(socket: MockWebSocket) {
  socket.emitOpen();
  socket.emitMessage(JSON.stringify(matchingServerStatus));
  return socket;
}

describe("Connection client behavior", () => {
  beforeEach(() => {
    MockWebSocket.instances = [];
    animationFrames.reset();
    visibilityListeners.clear();
    pageHidden = false;
    vi.stubGlobal(
      "fetch",
      vi.fn().mockResolvedValue({ ok: true, status: 204 }),
    );
    vi.stubGlobal("location", {
      protocol: "http:",
      host: "localhost:3940",
      pathname: "/",
    });
    vi.stubGlobal("WebSocket", MockWebSocket as unknown as typeof WebSocket);
    vi.stubGlobal("document", {
      get hidden() {
        return pageHidden;
      },
      addEventListener(type: string, listener: EventListener) {
        if (type === "visibilitychange") visibilityListeners.add(listener);
      },
      removeEventListener(type: string, listener: EventListener) {
        if (type === "visibilitychange") visibilityListeners.delete(listener);
      },
    });
    vi.stubGlobal("requestAnimationFrame", animationFrames.request);
    vi.stubGlobal("cancelAnimationFrame", animationFrames.cancel);
    vi.spyOn(console, "warn").mockImplementation(() => undefined);
  });

  afterEach(() => {
    vi.useRealTimers();
    vi.unstubAllGlobals();
    vi.restoreAllMocks();
  });

  it("delivers the catalog key only after the handshake and never reports it", () => {
    const logged = [
      vi.spyOn(console, "log"),
      vi.spyOn(console, "warn"),
      vi.spyOn(console, "error"),
    ];
    const conn = new Connection();
    const onCatalogKey = vi.fn();
    const onFrameFailure = vi.fn();
    const onControlMessage = vi.fn();
    conn.onCatalogKey = onCatalogKey;
    conn.onFrameFailure = onFrameFailure;
    conn.onControlMessage = onControlMessage;
    conn.connect();
    const ws = MockWebSocket.instances[0]!;
    const key = JSON.stringify({
      type: "catalog_key",
      key_id: "0123456789abcdef",
      key: "c2VjcmV0",
    });

    ws.emitOpen();
    ws.emitMessage(key);
    expect(onCatalogKey).not.toHaveBeenCalled();
    ws.emitMessage(JSON.stringify(matchingServerStatus));
    ws.emitMessage(key);

    expect(onCatalogKey).toHaveBeenCalledTimes(1);
    expect(onFrameFailure).not.toHaveBeenCalled();
    expect(onControlMessage).toHaveBeenCalledTimes(1);
    expect(
      logged.filter((spy) => JSON.stringify(spy.mock.calls).includes("c2Vj"))
        .length,
    ).toBe(0);
    for (const spy of logged) spy.mockRestore();
  });

  it("reports the frontend build ID in the websocket handshake", () => {
    const conn = new Connection("build+branch & revision");
    conn.connect();

    const url = new URL(MockWebSocket.instances[0]!.url);
    expect(url.pathname).toBe("/_/ws");
    expect(url.searchParams.get("build_id")).toBe("build+branch & revision");
    conn.disconnect();
  });

  it("counts only the page's first wait from the page load", async () => {
    vi.useFakeTimers();
    vi.resetModules();
    const { Connection: PageConnection } = await import("./connection");
    vi.advanceTimersByTime(5000);
    const waits: (ConnectionWait | null)[] = [];
    for (let i = 0; i < 2; i++) {
      const conn = new PageConnection();
      conn.onWaitChange = (wait) => waits.push(wait);
      vi.stubGlobal("crypto", {
        getRandomValues: crypto.getRandomValues.bind(crypto),
      });
      conn.connect();
      conn.disconnect();
    }
    expect(waits.map((wait) => wait?.since)).toEqual([0, 5000]);
  });

  it("says nothing of a saved-catalog read after a disconnect", () => {
    vi.useFakeTimers();
    const conn = new Connection();
    const onWaitChange = vi.fn();
    conn.onWaitChange = onWaitChange;
    conn.awaitSavedCatalog();
    conn.disconnect();
    onWaitChange.mockClear();
    vi.advanceTimersByTime(5000);
    expect(onWaitChange).not.toHaveBeenCalled();
  });

  describe("connection wait", () => {
    let conn: Connection;
    let socket: MockWebSocket;
    let waits: (ConnectionWait | null)[];
    const stages = () => waits.map((wait) => wait?.stage ?? null);
    const unseen = { status: 200, json: () => ({ seen: false }) };
    const seen = { status: 200, json: () => ({ seen: true }) };

    beforeEach(() => {
      vi.useFakeTimers();
      vi.stubGlobal("crypto", {
        getRandomValues: crypto.getRandomValues.bind(crypto),
      });
      // Whichever test runs first, the one under test is not the page's first.
      new Connection();
      vi.advanceTimersByTime(1000);
      conn = new Connection();
      waits = [];
      conn.onWaitChange = (wait) => {
        // connect() republishes the unchanged wait.
        if (waits.at(-1) !== wait) waits.push(wait);
      };
      conn.connect();
      socket = MockWebSocket.instances[0]!;
      socket.readyState = MockWebSocket.CONNECTING;
    });

    afterEach(() => {
      conn.disconnect();
    });

    it("generates a fresh attempt ID without secure-context APIs", () => {
      const first = new URL(socket.url).searchParams.get("attempt");
      conn.connect();
      const second = new URL(MockWebSocket.instances[1]!.url).searchParams.get(
        "attempt",
      );
      expect(first).toMatch(/^[a-f0-9]{32}$/);
      expect(second).toMatch(/^[a-f0-9]{32}$/);
      expect(second).not.toBe(first);
    });

    it("starts as connecting and ends at the matching handshake", () => {
      expect(waits).toEqual([{ stage: "connecting", since: 1000 }]);
      completeHandshake(socket);
      expect(stages()).toEqual(["connecting", "opening", null]);
    });

    it.each(["open", "close"] as const)(
      "reports an unseen attempt as delayed until %s",
      async (action) => {
        vi.mocked(fetch).mockResolvedValueOnce(unseen as unknown as Response);
        await vi.advanceTimersByTimeAsync(2999);
        expect(fetch).not.toHaveBeenCalled();
        await vi.advanceTimersByTimeAsync(1);
        const attempt = new URL(socket.url).searchParams.get("attempt");
        expect(fetch).toHaveBeenCalledExactlyOnceWith(
          `/_/api/websocket-attempt?attempt=${attempt}`,
          { cache: "no-store" },
        );
        expect(stages()).toEqual(["connecting", "delayed"]);
        if (action === "open") socket.emitOpen();
        else void socket.emitClose();
        expect(stages()).toEqual([
          "connecting",
          "delayed",
          action === "open" ? "opening" : "connecting",
        ]);
      },
    );

    const answers = (response: unknown) => () =>
      vi.mocked(fetch).mockResolvedValueOnce(response as Response);
    const inconclusive: [string, () => void][] = [
      [
        "a network error",
        () => vi.mocked(fetch).mockRejectedValueOnce(new Error("offline")),
      ],
      ["a 401", answers({ status: 401 })],
      ["a 502", answers({ status: 502 })],
      [
        "an unparsable body",
        answers({
          status: 200,
          json: () => Promise.reject(new SyntaxError("Unexpected token <")),
        }),
      ],
      [
        "an interrupted body",
        answers({
          status: 200,
          json: () => Promise.reject(new TypeError("network error")),
        }),
      ],
    ];

    it("reports a seen attempt as opening", async () => {
      answers(seen)();
      await vi.advanceTimersByTimeAsync(3000);
      expect(stages()).toEqual(["connecting", "opening"]);
    });

    it.each(inconclusive)(
      "leaves the initial dial's stage after %s",
      async (_name, respond) => {
        const onSessionEnded = vi.fn();
        conn.onSessionEnded = onSessionEnded;
        respond();
        await vi.advanceTimersByTimeAsync(6000);
        expect(fetch).toHaveBeenCalledTimes(1);
        expect(stages()).toEqual(["connecting"]);
        expect(onSessionEnded).not.toHaveBeenCalled();
      },
    );

    it.each(inconclusive)(
      "leaves a reconnect dial opening after %s",
      async (_name, respond) => {
        completeHandshake(socket);
        void socket.emitClose();
        await vi.advanceTimersByTimeAsync(1000);
        const next = MockWebSocket.instances[1]!;
        next.readyState = MockWebSocket.CONNECTING;
        vi.mocked(fetch).mockClear();
        respond();
        await vi.advanceTimersByTimeAsync(3000);
        expect(fetch).toHaveBeenCalledTimes(1);
        expect(waits.at(-1)?.stage).toBe("opening");
      },
    );

    it("stops reporting the server unreachable once a probe returns 401", async () => {
      completeHandshake(socket);
      void socket.emitClose();
      vi.mocked(fetch).mockResolvedValueOnce({ status: 502 } as Response);
      await vi.advanceTimersByTimeAsync(1000);
      expect(waits.at(-1)?.stage).toBe("unreachable");
      vi.mocked(fetch).mockResolvedValueOnce({ status: 401 } as Response);
      await vi.advanceTimersByTimeAsync(2000);
      expect(waits.at(-1)?.stage).toBe("connecting");
    });

    it.each(["open", "disconnect"] as const)(
      "cancels the delay check on %s before the timer expires",
      async (action) => {
        if (action === "open") socket.emitOpen();
        else conn.disconnect();
        await vi.advanceTimersByTimeAsync(3000);
        expect(fetch).not.toHaveBeenCalled();
        expect(stages()).not.toContain("delayed");
      },
    );

    it("ignores an unseen result when the socket opened during the check", async () => {
      let resolve!: (response: Response) => void;
      vi.mocked(fetch).mockReturnValueOnce(
        new Promise<Response>((complete) => {
          resolve = complete;
        }),
      );
      await vi.advanceTimersByTimeAsync(3000);
      expect(fetch).toHaveBeenCalledTimes(1);
      socket.emitOpen();
      resolve(unseen as unknown as Response);
      await vi.advanceTimersByTimeAsync(0);
      expect(stages()).toEqual(["connecting", "opening"]);
    });

    it("keeps the start of a wait across probes and restarts it on disconnect", async () => {
      completeHandshake(socket);
      vi.advanceTimersByTime(4000);
      vi.setSystemTime(0);
      void socket.emitClose();
      expect(waits.at(-1)).toEqual({ stage: "connecting", since: 5000 });

      vi.mocked(fetch).mockRejectedValueOnce(new Error("offline"));
      await vi.advanceTimersByTimeAsync(1000);
      expect(waits.at(-1)).toEqual({ stage: "unreachable", since: 5000 });
      vi.mocked(fetch).mockResolvedValueOnce({ status: 502 } as Response);
      await vi.advanceTimersByTimeAsync(2000);
      expect(waits.at(-1)).toEqual({ stage: "unreachable", since: 5000 });

      await vi.advanceTimersByTimeAsync(4000);
      expect(MockWebSocket.instances).toHaveLength(2);
      expect(waits.at(-1)).toEqual({ stage: "opening", since: 5000 });

      void MockWebSocket.instances[1]!.emitClose();
      expect(waits.at(-1)).toEqual({ stage: "connecting", since: 5000 });
    });
  });

  it("omits a configure draft while preserving an ordinary explicit empty draft", () => {
    const conn = new Connection();
    conn.connect();
    const socket = completeHandshake(MockWebSocket.instances[0]!);

    conn.createTask(
      "cydo-config",
      "/config",
      "configure",
      undefined,
      "codex",
      "settings",
    );
    conn.createTask(
      "workspace",
      "/project",
      "entry",
      "",
      undefined,
      "ordinary",
    );

    expect(socket.send.mock.calls).toEqual([
      [
        JSON.stringify({
          type: "create_task",
          workspace: "cydo-config",
          project_path: "/config",
          entry_point: "configure",
          agent_name: "codex",
          correlation_id: "settings",
        }),
      ],
      [
        JSON.stringify({
          type: "create_task",
          workspace: "workspace",
          project_path: "/project",
          entry_point: "entry",
          draft: "",
          correlation_id: "ordinary",
        }),
      ],
    ]);
    conn.disconnect();
  });

  it("writes the composer with its server revision and correlation ID", () => {
    const conn = new Connection();
    conn.connect();
    const socket = completeHandshake(MockWebSocket.instances[0]!);
    const request = {
      type: "set_draft" as const,
      tid: 42,
      base_rev: 3,
      content: "composer text",
      correlation_id: "draft-write",
      trigger: "edit" as const,
    };
    expect(conn.writeComposer(request)).toBe(true);
    expect(socket.send).toHaveBeenCalledExactlyOnceWith(
      JSON.stringify(request),
    );
    conn.disconnect();
  });

  it("reports a draft frame as unsent when the socket is closed", () => {
    const conn = new Connection();
    expect(
      conn.writeComposer({
        type: "set_draft",
        tid: 42,
        base_rev: 3,
        content: "local draft",
      }),
    ).toBe(false);
  });

  it("reports the first matching handshake after an unsuccessful initial attempt", async () => {
    vi.useFakeTimers();
    const conn = new Connection();
    const onStatusChange = vi.fn();
    conn.onStatusChange = onStatusChange;

    conn.connect();
    await MockWebSocket.instances[0]!.emitClose();
    await vi.runOnlyPendingTimersAsync();
    expect(onStatusChange).not.toHaveBeenCalled();

    completeHandshake(MockWebSocket.instances[1]!);
    expect(onStatusChange).toHaveBeenCalledExactlyOnceWith("connected");
  });

  it("reports connection loss once and resets backoff after a matching handshake", async () => {
    vi.useFakeTimers();
    const conn = new Connection();
    const onStatusChange = vi.fn();
    conn.onStatusChange = onStatusChange;

    conn.connect();
    completeHandshake(MockWebSocket.instances[0]!).emitClose();
    expect(onStatusChange.mock.calls).toEqual([
      ["connected"],
      ["disconnected"],
    ]);
    expect(fetch).not.toHaveBeenCalled();

    await vi.advanceTimersByTimeAsync(1000);
    expect(MockWebSocket.instances).toHaveLength(2);
    const secondSocket = MockWebSocket.instances[1]!;
    secondSocket.emitOpen();
    secondSocket.emitClose();

    await vi.advanceTimersByTimeAsync(1999);
    expect(fetch).toHaveBeenCalledTimes(1);
    expect(MockWebSocket.instances).toHaveLength(2);
    await vi.advanceTimersByTimeAsync(1);
    expect(MockWebSocket.instances).toHaveLength(3);
    expect(onStatusChange).toHaveBeenCalledTimes(2);

    const thirdSocket = completeHandshake(MockWebSocket.instances[2]!);
    expect(onStatusChange.mock.calls).toEqual([
      ["connected"],
      ["disconnected"],
      ["connected"],
    ]);
    thirdSocket.emitClose();
    await vi.advanceTimersByTimeAsync(1000);
    expect(MockWebSocket.instances).toHaveLength(4);
    conn.disconnect();
  });

  it("reports an ended session once and stops reconnecting after a 401 probe", async () => {
    vi.useFakeTimers();
    const probe = vi.fn().mockResolvedValue({ ok: false, status: 401 });
    vi.stubGlobal("fetch", probe);
    const conn = new Connection();
    const onSessionEnded = vi.fn();
    conn.onSessionEnded = onSessionEnded;

    conn.connect();
    MockWebSocket.instances[0]!.emitClose();
    await vi.advanceTimersByTimeAsync(999);
    expect(probe).not.toHaveBeenCalled();
    await vi.advanceTimersByTimeAsync(1);

    expect(probe).toHaveBeenCalledExactlyOnceWith("/_/auth/status", {
      cache: "no-store",
    });
    expect(onSessionEnded).toHaveBeenCalledOnce();
    expect(vi.getTimerCount()).toBe(0);
    expect(MockWebSocket.instances).toHaveLength(1);
  });

  it("backs off failed HTTP probes and reconnects as soon as one succeeds", async () => {
    vi.useFakeTimers();
    const fetchProbe = vi
      .fn()
      .mockRejectedValueOnce(new TypeError("offline"))
      .mockResolvedValue({ ok: false, status: 502 });
    vi.stubGlobal("fetch", fetchProbe);
    const conn = new Connection();

    conn.connect();
    MockWebSocket.instances[0]!.emitClose();
    const delays = [1000, 2000, 4000, 8000, 10_000];
    for (const [index, delay] of delays.entries()) {
      await vi.advanceTimersByTimeAsync(delay - 1);
      expect(fetchProbe).toHaveBeenCalledTimes(index);
      await vi.advanceTimersByTimeAsync(1);
      expect(fetchProbe).toHaveBeenNthCalledWith(index + 1, "/_/auth/status", {
        cache: "no-store",
      });
      expect(MockWebSocket.instances).toHaveLength(1);
    }

    fetchProbe.mockResolvedValueOnce({ ok: true, status: 204 });
    await vi.advanceTimersByTimeAsync(9999);
    expect(fetchProbe).toHaveBeenCalledTimes(5);
    await vi.advanceTimersByTimeAsync(1);
    expect(fetchProbe).toHaveBeenCalledTimes(6);
    expect(MockWebSocket.instances).toHaveLength(2);
    conn.disconnect();
  });

  it("ignores an in-flight reconnect probe after disconnect", async () => {
    vi.useFakeTimers();
    let resolve!: (response: Response) => void;
    vi.mocked(fetch).mockReturnValueOnce(
      new Promise<Response>((complete) => {
        resolve = complete;
      }),
    );
    const conn = new Connection();

    conn.connect();
    MockWebSocket.instances[0]!.emitClose();
    await vi.advanceTimersByTimeAsync(1000);
    expect(fetch).toHaveBeenCalledOnce();

    conn.disconnect();
    resolve(new Response(null, { status: 204 }));
    await vi.advanceTimersByTimeAsync(0);
    expect(MockWebSocket.instances).toHaveLength(1);
    expect(vi.getTimerCount()).toBe(0);
  });

  it("reports invalid JSON payloads through onClientError", () => {
    const conn = new Connection();
    const errors: string[] = [];
    conn.onClientError = (message) => {
      errors.push(message);
    };

    conn.connect();
    const ws = MockWebSocket.instances[0]!;
    ws.emitMessage("{bad json");

    expect(errors).toHaveLength(1);
    expect(errors[0]).toContain("Failed to parse WebSocket message");
    expect(ws.close).not.toHaveBeenCalled();
  });

  it("invalidates the reconnect offer when synchronous frame dispatch throws", async () => {
    vi.useFakeTimers();
    pageHidden = true;
    const checkpoint = { epoch: "test", rev: 0 };
    let offer: typeof checkpoint | undefined = checkpoint;
    const conn = new Connection(undefined, undefined, () => offer);
    conn.onFrameFailure = () => {
      offer = undefined;
    };
    conn.onControlMessage = (message) => {
      if (message.type === "workspaces_list")
        throw new Error("Cannot apply workspaces");
    };
    const onError = vi.fn();
    conn.onClientError = onError;

    conn.connect();
    const first = completeHandshake(MockWebSocket.instances[0]!);
    expect(new URL(first.url).searchParams.get("catalog_rev")).toBe("0");
    first.emitMessage(
      JSON.stringify({ type: "workspaces_list", workspaces: [] }),
    );
    expect(onError).toHaveBeenCalledExactlyOnceWith(
      expect.stringContaining("workspaces_list"),
    );
    await first.emitClose();
    await vi.runOnlyPendingTimersAsync();

    const reconnect = new URL(MockWebSocket.instances[1]!.url);
    expect(reconnect.searchParams.has("catalog_epoch")).toBe(false);
    expect(reconnect.searchParams.has("catalog_rev")).toBe(false);
    conn.disconnect();
  });

  it("reports connected before dispatching a matching handshake", () => {
    const conn = new Connection();
    const received: string[] = [];
    const onMismatch = vi.fn();
    conn.onStatusChange = (status) => received.push(status);
    conn.onControlMessage = (msg) => received.push(msg.type);
    conn.onTaskMessage = (tid) => received.push(`task:${tid}`);
    conn.onProtocolMismatch = onMismatch;

    conn.connect();
    const socket = MockWebSocket.instances[0]!;
    socket.emitOpen();
    expect(received).toEqual([]);
    conn.writeComposer({
      type: "seal_draft",
      tid: 7,
      base_rev: 0,
      text: "hello",
      composer: "",
      image_ids: [],
      item_id: "item-id",
      correlation_id: "seal-id",
    });
    expect(socket.send).not.toHaveBeenCalled();

    socket.emitMessage(JSON.stringify(matchingServerStatus));
    socket.emitMessage(taskEvent(7));

    expect(received).toEqual(["connected", "server_status", "task:7"]);
    expect(onMismatch).not.toHaveBeenCalled();
  });

  it("blocks inbound and outbound traffic on a fingerprint mismatch", () => {
    const conn = new Connection();
    const onMismatch = vi.fn();
    const onStatus = vi.fn();
    const onControl = vi.fn();
    const onTask = vi.fn();
    conn.onProtocolMismatch = onMismatch;
    conn.onStatusChange = onStatus;
    conn.onControlMessage = onControl;
    conn.onTaskMessage = onTask;

    conn.connect();
    const socket = MockWebSocket.instances[0]!;
    socket.emitOpen();
    socket.emitMessage(
      JSON.stringify({
        ...matchingServerStatus,
        protocol_fingerprint: "different",
      }),
    );
    socket.emitMessage(tasksList(true));
    socket.emitMessage(taskEvent(7));
    conn.writeComposer({
      type: "seal_draft",
      tid: 7,
      base_rev: 0,
      text: "hello",
      composer: "",
      image_ids: [],
      item_id: "item-id",
      correlation_id: "seal-id",
    });

    expect(onMismatch).toHaveBeenCalledExactlyOnceWith(
      matchingServerStatus.build_id,
    );
    expect(onStatus).not.toHaveBeenCalled();
    expect(onControl).not.toHaveBeenCalled();
    expect(onTask).not.toHaveBeenCalled();
    expect(animationFrames.pendingIds()).toEqual([]);
    expect(socket.send).not.toHaveBeenCalled();
    expect(socket.close).not.toHaveBeenCalled();
  });

  it.each([
    {
      name: "a legacy workspaces_list first frame",
      frame: { type: "workspaces_list", workspaces: [] },
      buildId: null,
    },
    {
      name: "a server_status without a fingerprint",
      frame: { ...matchingServerStatus, protocol_fingerprint: undefined },
      buildId: matchingServerStatus.build_id,
    },
  ])("blocks $name", ({ frame, buildId }) => {
    const conn = new Connection();
    const onMismatch = vi.fn();
    const onControl = vi.fn();
    conn.onProtocolMismatch = onMismatch;
    conn.onControlMessage = onControl;

    conn.connect();
    const socket = MockWebSocket.instances[0]!;
    socket.emitOpen();
    socket.emitMessage(JSON.stringify(frame));
    socket.emitMessage(JSON.stringify(matchingServerStatus));

    expect(onMismatch).toHaveBeenCalledExactlyOnceWith(buildId);
    expect(onControl).not.toHaveBeenCalled();
  });

  it.each(["{bad json", "", "bare text"])(
    "blocks the socket after an undecodable first frame %j",
    (frame) => {
      const conn = new Connection();
      const onMismatch = vi.fn();
      const onStatus = vi.fn();
      const onControl = vi.fn();
      const onTask = vi.fn();
      conn.onProtocolMismatch = onMismatch;
      conn.onStatusChange = onStatus;
      conn.onControlMessage = onControl;
      conn.onTaskMessage = onTask;

      conn.connect();
      const socket = MockWebSocket.instances[0]!;
      socket.emitOpen();
      socket.emitMessage(frame);
      socket.emitMessage(JSON.stringify(matchingServerStatus));
      socket.emitMessage(tasksList(true));
      socket.emitMessage(taskEvent(7));
      conn.writeComposer({
        type: "seal_draft",
        tid: 7,
        base_rev: 0,
        text: "hello",
        composer: "",
        image_ids: [],
        item_id: "item-id",
        correlation_id: "seal-id",
      });

      expect(onMismatch).toHaveBeenCalledExactlyOnceWith(null);
      expect(onStatus).not.toHaveBeenCalled();
      expect(onControl).not.toHaveBeenCalled();
      expect(onTask).not.toHaveBeenCalled();
      expect(socket.send).not.toHaveBeenCalled();
      expect(socket.close).not.toHaveBeenCalled();
    },
  );

  it("accepts a matching handshake on the socket after a blocked one closes", async () => {
    vi.useFakeTimers();
    const conn = new Connection();
    const onMismatch = vi.fn();
    const onStatus = vi.fn();
    const onControl = vi.fn();
    conn.onProtocolMismatch = onMismatch;
    conn.onStatusChange = onStatus;
    conn.onControlMessage = onControl;

    conn.connect();
    const firstSocket = MockWebSocket.instances[0]!;
    firstSocket.emitOpen();
    firstSocket.emitMessage(
      JSON.stringify({ type: "workspaces_list", workspaces: [] }),
    );
    expect(onMismatch).toHaveBeenCalledExactlyOnceWith(null);
    await firstSocket.emitClose();
    await vi.runOnlyPendingTimersAsync();

    const socket = completeHandshake(MockWebSocket.instances[1]!);
    socket.emitMessage(tasksList(true));
    expect(onStatus).toHaveBeenCalledExactlyOnceWith("connected");
    expect(onControl.mock.calls).toEqual([
      [matchingServerStatus],
      [JSON.parse(tasksList(true))],
    ]);
    expect(onMismatch).toHaveBeenCalledOnce();
  });

  it("reports task envelopes missing both event payload forms", () => {
    const conn = new Connection();
    const errors: string[] = [];
    conn.onClientError = (message) => {
      errors.push(message);
    };

    conn.connect();
    const ws = completeHandshake(MockWebSocket.instances[0]!);
    ws.emitMessage(JSON.stringify({ tid: 7, seq: 1 }));

    expect(errors).toEqual([
      "Invalid task envelope for task 7: missing event payload",
    ]);
  });

  it.each([
    ["harness", "native-uuid", undefined],
    ["browser", "browser-nonce", "browser-nonce"],
  ])(
    "routes the explicit browser nonce and native UUID for %s messages",
    (_origin, correlationId, browserNonce) => {
      const conn = new Connection();
      const unconfirmed = vi.fn();
      conn.onUnconfirmedUserMessage = unconfirmed;

      const nativeUuid = "native-uuid";
      const event = {
        type: "item/started",
        item_type: "user_message",
        item_id: nativeUuid,
        content: [{ type: "text", text: "hello" }],
        pending: true,
      };
      conn.connect();
      completeHandshake(MockWebSocket.instances[0]!).emitMessage(
        JSON.stringify({
          tid: 7,
          unconfirmedUserEvent: event,
          base: null,
          seq: 0,
          correlation_id: correlationId,
          browser_nonce: browserNonce,
          native_uuid: nativeUuid,
        }),
      );

      expect(unconfirmed).toHaveBeenCalledExactlyOnceWith(
        7,
        event,
        browserNonce,
        nativeUuid,
        false,
        0,
        correlationId,
        null,
      );
    },
  );

  it("sends a draft selection with only explicitly provided fields", () => {
    const conn = new Connection();
    conn.connect();
    const ws = completeHandshake(MockWebSocket.instances[0]!);
    ws.send.mockClear();
    conn.setDraftSelection(71, { entryPoint: "other" }, "selection-1");
    conn.setDraftSelection(
      71,
      { entryPoint: "other", agent: "chosen", overrides: {} },
      "selection-2",
    );
    conn.setDraftSelection(
      71,
      { overrides: { effort: "high" } },
      "selection-3",
    );
    expect(
      ws.send.mock.calls.map(([frame]) => JSON.parse(String(frame)) as unknown),
    ).toEqual([
      {
        type: "set_draft_selection",
        tid: 71,
        entry_point: "other",
        correlation_id: "selection-1",
      },
      {
        type: "set_draft_selection",
        tid: 71,
        entry_point: "other",
        agent_name: "chosen",
        selection_overrides: {},
        correlation_id: "selection-2",
      },
      {
        type: "set_draft_selection",
        tid: 71,
        selection_overrides: { effort: "high" },
        correlation_id: "selection-3",
      },
    ]);
  });

  it("reports unknown top-level websocket messages", () => {
    const conn = new Connection();
    const errors: string[] = [];
    conn.onClientError = (message) => {
      errors.push(message);
    };

    conn.connect();
    const ws = completeHandshake(MockWebSocket.instances[0]!);
    ws.emitMessage(JSON.stringify({ type: "future_protocol", payload: {} }));

    expect(errors).toEqual(["Unknown WebSocket message type: future_protocol"]);
  });

  it("routes agent_usage as a control message", () => {
    const conn = new Connection();
    const controls = vi.fn<NonNullable<Connection["onControlMessage"]>>();
    conn.onControlMessage = controls;
    const usage: AgentUsageMessage = {
      type: "agent_usage",
      agent: "claude",
      provider_account_label: "claude",
      updated_at: 1715702400,
      rows: [
        {
          id: "five_hour",
          label: "5h",
          period_seconds: 18_000,
          observed_at: 1,
          measure: { kind: "percent", utilization: 42.5 },
          resets_at: 1715703000,
        },
      ],
    };

    conn.connect();
    const ws = completeHandshake(MockWebSocket.instances[0]!);
    ws.emitMessage(JSON.stringify(usage));

    expect(controls.mock.calls.map(([message]) => message.type)).toEqual([
      "server_status",
      "agent_usage",
    ]);
    expect(controls.mock.calls[1]).toStrictEqual([usage]);
  });

  describe("incremental task-list gate", () => {
    it("dispatches a terminal first list immediately and drains later raw frames FIFO after two animation frames", () => {
      const conn = new Connection();
      const received: string[] = [];
      const parse = vi.spyOn(JSON, "parse");
      conn.onControlMessage = (message) => {
        received.push(
          message.type === "tasks_list"
            ? `tasks_list:${message.complete}`
            : message.type,
        );
      };
      conn.onTaskMessage = (tid) => received.push(`task:${tid}`);

      conn.connect();
      const ws = completeHandshake(MockWebSocket.instances[0]!);
      parse.mockClear();
      ws.emitMessage(tasksList(true));

      expect(received).toEqual(["server_status", "tasks_list:true"]);
      expect(parse).toHaveBeenCalledTimes(1);
      expect(animationFrames.pendingIds()).toHaveLength(1);

      ws.emitMessage(JSON.stringify({ type: "task_updated", catalog_rev: 1 }));
      ws.emitMessage(taskEvent(7));
      ws.emitMessage(JSON.stringify({ type: "title_update" }));

      expect(received).toEqual(["server_status", "tasks_list:true"]);
      expect(parse).toHaveBeenCalledTimes(1);

      animationFrames.runNext();

      expect(received).toEqual(["server_status", "tasks_list:true"]);
      expect(parse).toHaveBeenCalledTimes(1);
      expect(animationFrames.pendingIds()).toHaveLength(1);

      animationFrames.runNext();

      expect(received).toEqual([
        "server_status",
        "tasks_list:true",
        "task_updated",
        "task:7",
        "title_update",
      ]);
      expect(parse).toHaveBeenCalledTimes(4);
      expect(animationFrames.pendingIds()).toEqual([]);
    });

    it.each([
      ["a non-boolean complete flag", "false", []],
      ["a non-array tasks payload", false, {}],
    ])("reports %s as a client error", (_description, complete, tasks) => {
      const conn = new Connection();
      const errors: string[] = [];
      const controls = vi.fn();
      conn.onClientError = (message) => errors.push(message);
      conn.onControlMessage = controls;

      conn.connect();
      completeHandshake(MockWebSocket.instances[0]!).emitMessage(
        tasksList(complete, tasks),
      );

      expect(controls).toHaveBeenCalledExactlyOnceWith(matchingServerStatus);
      expect(errors).toHaveLength(1);
      expect(errors[0]).toContain("Failed to parse WebSocket message");
      expect(animationFrames.pendingIds()).toEqual([]);
    });

    it("does not pause when the first task list arrives while hidden", () => {
      setPageHidden(true);
      const conn = new Connection();
      const received: string[] = [];
      conn.onControlMessage = (message) => received.push(message.type);
      conn.onTaskMessage = (tid) => received.push(`task:${tid}`);

      conn.connect();
      const ws = completeHandshake(MockWebSocket.instances[0]!);
      ws.emitMessage(tasksList(false));
      ws.emitMessage(taskEvent(3));

      expect(received).toEqual(["server_status", "tasks_list", "task:3"]);
      expect(animationFrames.pendingIds()).toEqual([]);
    });

    it("cancels the gate and drains queued frames when the page becomes hidden", () => {
      const conn = new Connection();
      const received: string[] = [];
      conn.onControlMessage = (message) => received.push(message.type);
      conn.onTaskMessage = (tid) => received.push(`task:${tid}`);

      conn.connect();
      const ws = completeHandshake(MockWebSocket.instances[0]!);
      ws.emitMessage(tasksList(false));
      const firstFrame = animationFrames.pendingIds()[0]!;
      ws.emitMessage(taskEvent(3));

      setPageHidden(true);
      emitVisibilityChange();

      expect(received).toEqual(["server_status", "tasks_list", "task:3"]);
      expect(animationFrames.cancelled).toContain(firstFrame);
      expect(animationFrames.pendingIds()).toEqual([]);

      animationFrames.run(firstFrame, true);
      expect(received).toEqual(["server_status", "tasks_list", "task:3"]);
    });

    it("cleans up the gate when first-list dispatch throws", () => {
      const conn = new Connection();
      const errors: string[] = [];
      const taskMessages = vi.fn();
      conn.onClientError = (message) => errors.push(message);
      conn.onTaskMessage = taskMessages;

      conn.connect();
      const ws = completeHandshake(MockWebSocket.instances[0]!);
      conn.onControlMessage = () => {
        throw new Error("render failed");
      };
      ws.emitMessage(tasksList(false));

      expect(errors).toHaveLength(1);
      expect(animationFrames.cancelled).toHaveLength(1);
      expect(animationFrames.pendingIds()).toEqual([]);

      ws.emitMessage(taskEvent(9));
      expect(taskMessages).toHaveBeenCalledOnce();
      expect(taskMessages.mock.calls[0]?.slice(0, 2)).toEqual([
        9,
        { type: "turn/stop" },
      ]);
    });

    it("drops queued frames and stale release callbacks after close and reconnect", async () => {
      vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
      const conn = new Connection();
      const received: string[] = [];
      conn.onControlMessage = (message) => {
        received.push(
          message.type === "tasks_list"
            ? `tasks_list:${message.complete}`
            : message.type,
        );
      };
      conn.onTaskMessage = (tid) => received.push(`task:${tid}`);

      conn.connect();
      const firstSocket = completeHandshake(MockWebSocket.instances[0]!);
      firstSocket.emitMessage(tasksList(false));
      animationFrames.runNext();
      const staleRelease = animationFrames.pendingIds()[0]!;
      firstSocket.emitMessage(taskEvent(1));
      await firstSocket.emitClose();

      expect(animationFrames.cancelled).toContain(staleRelease);

      await vi.advanceTimersByTimeAsync(1000);
      animationFrames.run(staleRelease, true);
      firstSocket.emitMessage(taskEvent(2));

      expect(received).toEqual(["server_status", "tasks_list:false"]);

      const secondSocket = completeHandshake(MockWebSocket.instances[1]!);
      secondSocket.emitMessage(tasksList(true));
      expect(received).toEqual([
        "server_status",
        "tasks_list:false",
        "server_status",
        "tasks_list:true",
      ]);
    });

    it("drops an in-flight raw frame after explicit disconnect", () => {
      const conn = new Connection();
      const taskMessages = vi.fn();
      conn.onTaskMessage = taskMessages;

      conn.connect();
      const ws = completeHandshake(MockWebSocket.instances[0]!);
      conn.disconnect();
      ws.emitMessage(taskEvent(7));

      expect(taskMessages).not.toHaveBeenCalled();
    });

    it("stops a local queue drain when its first callback disconnects", () => {
      const conn = new Connection();
      const received: string[] = [];
      conn.onControlMessage = (message) => {
        received.push(message.type);
        if (message.type === "task_updated") conn.disconnect();
      };
      conn.onTaskMessage = (tid) => received.push(`task:${tid}`);

      conn.connect();
      const ws = completeHandshake(MockWebSocket.instances[0]!);
      ws.emitMessage(tasksList(false));
      ws.emitMessage(JSON.stringify({ type: "task_updated", catalog_rev: 1 }));
      ws.emitMessage(taskEvent(8));

      animationFrames.runNext();
      animationFrames.runNext();

      expect(received).toEqual(["server_status", "tasks_list", "task_updated"]);
    });

    it("discards queued and later raw frames after an error teardown", () => {
      const conn = new Connection();
      const received: string[] = [];
      conn.onControlMessage = (message) => {
        received.push(
          message.type === "tasks_list"
            ? `tasks_list:${message.complete}`
            : message.type,
        );
      };
      conn.onTaskMessage = (tid) => received.push(`task:${tid}`);

      conn.connect();
      const ws = completeHandshake(MockWebSocket.instances[0]!);
      ws.emitMessage(tasksList(false));
      const staleRelease = animationFrames.pendingIds()[0]!;
      ws.emitMessage(taskEvent(9));
      ws.emitError();
      animationFrames.run(staleRelease, true);
      ws.emitMessage(taskEvent(10));

      expect(ws.close).toHaveBeenCalledOnce();
      expect(received).toEqual(["server_status", "tasks_list:false"]);
    });

    it("defers queued binary decoding and parsing until the second animation frame", () => {
      const conn = new Connection();
      const received: string[] = [];
      const decode = vi.spyOn(TextDecoder.prototype, "decode");
      const parse = vi.spyOn(JSON, "parse");
      conn.onControlMessage = (message) => received.push(message.type);
      conn.onTaskMessage = (tid) => received.push(`task:${tid}`);

      conn.connect();
      const ws = completeHandshake(MockWebSocket.instances[0]!);
      ws.emitMessage(tasksList(true));
      decode.mockClear();
      parse.mockClear();

      const binaryTask = new TextEncoder().encode(taskEvent(11)).buffer;
      ws.emitMessage(binaryTask);

      expect(decode).not.toHaveBeenCalled();
      expect(parse).not.toHaveBeenCalled();

      animationFrames.runNext();

      expect(decode).not.toHaveBeenCalled();
      expect(parse).not.toHaveBeenCalled();

      animationFrames.runNext();

      expect(decode).toHaveBeenCalledOnce();
      expect(parse).toHaveBeenCalledOnce();
      expect(received).toEqual(["server_status", "tasks_list", "task:11"]);
    });
  });

  it("routes correlated create rejections as control messages", () => {
    const conn = new Connection();
    const controls: unknown[] = [];
    conn.onControlMessage = (msg) => controls.push(msg);

    const rejections = [
      {
        type: "task_write_result",
        tid: -1,
        correlation_id: "create-id",
        error: "Unknown entry point",
      },
    ];

    conn.connect();
    const socket = completeHandshake(MockWebSocket.instances[0]!);
    for (const rejection of rejections) {
      socket.emitMessage(JSON.stringify(rejection));
    }

    expect(controls).toEqual([matchingServerStatus, ...rejections]);
  });

  it("accepts Copilot native history operations", () => {
    const conn = new Connection();
    const controls = vi.fn();
    conn.onControlMessage = controls;
    conn.connect();
    const frame = {
      type: "history_operations",
      tid: 1,
      history_operations: {
        fork: { user: "copilot_native" },
        undo: { agent_turn: "copilot_native" },
      },
    };
    completeHandshake(MockWebSocket.instances[0]!).emitMessage(
      JSON.stringify(frame),
    );
    expect(controls).toHaveBeenCalledWith(frame);
  });

  it("rejects malformed history operation policies", () => {
    const conn = new Connection();
    const errors: string[] = [];
    conn.onClientError = (message) => errors.push(message);
    conn.connect();
    completeHandshake(MockWebSocket.instances[0]!).emitMessage(
      JSON.stringify({
        type: "history_operations",
        tid: 1,
        history_operations: {
          fork: { user: "unknown" },
          undo: { user: "jsonl" },
        },
      }),
    );
    expect(errors).toHaveLength(1);
    expect(errors[0]).toContain("Failed to parse WebSocket message");
  });

  it("validates the optional compact operation policy", () => {
    const conn = new Connection();
    const controls = vi.fn();
    const errors = vi.fn();
    conn.onControlMessage = controls;
    conn.onClientError = errors;
    conn.connect();
    const socket = completeHandshake(MockWebSocket.instances[0]!);
    const message = {
      type: "history_operations",
      tid: 1,
      history_operations: { fork: {}, undo: {} },
    };
    for (const compact of [
      undefined,
      { mechanism: "claude_command", instructions: true, ready: true },
      { mechanism: "codex_native" },
      { mechanism: "codex_native", instructions: false, ready: false },
      { mechanism: "copilot_native", instructions: true, ready: true },
    ]) {
      const policy = {
        ...message,
        history_operations: {
          ...message.history_operations,
          ...(compact === undefined ? {} : { compact }),
        },
      };
      socket.emitMessage(JSON.stringify(policy));
      expect(controls).toHaveBeenLastCalledWith(policy);
    }
    expect(errors).not.toHaveBeenCalled();
    controls.mockClear();

    const malformed = [
      null,
      [],
      "codex_native",
      {},
      { mechanism: "none" },
      { mechanism: "claude_command", instructions: "true" },
      { mechanism: "codex_native", ready: null },
    ];
    for (const compact of malformed) {
      socket.emitMessage(
        JSON.stringify({
          ...message,
          history_operations: { ...message.history_operations, compact },
        }),
      );
    }
    expect(errors).toHaveBeenCalledTimes(malformed.length);
    expect(controls).not.toHaveBeenCalled();
  });

  it("routes a boundary patch as a sequenced task event", () => {
    const conn = new Connection();
    const ordinary = vi.fn();
    conn.onTaskMessage = ordinary;
    conn.connect();
    const event = {
      type: "cydo/event_patch",
      boundary: { anchor: "a", kind: "agent_turn" },
      native_uuid_ambiguous: false,
    };
    completeHandshake(MockWebSocket.instances[0]!).emitMessage(
      JSON.stringify({ tid: 7, seq: 4, ts: 9, base: 3, event }),
    );
    expect(ordinary).toHaveBeenCalledExactlyOnceWith(
      7,
      event,
      4,
      9,
      expect.objectContaining({ base: 3 }),
      undefined,
    );
  });
  it("sends a request to background the specified tool call", () => {
    const conn = new Connection();
    conn.connect();

    const ws = completeHandshake(MockWebSocket.instances[0]!);
    conn.backgroundToolCall(3, "toolu_x");

    expect(ws.send).toHaveBeenCalledExactlyOnceWith(
      JSON.stringify({
        type: "background_tool_call",
        tid: 3,
        tool_use_id: "toolu_x",
      }),
    );
  });

  it("sends task promotion with its target workspace", () => {
    const conn = new Connection();
    conn.connect();

    const ws = completeHandshake(MockWebSocket.instances[0]!);
    conn.promoteTask(7, "destination");

    expect(ws.send).toHaveBeenCalledWith(
      JSON.stringify({
        type: "promote_task",
        tid: 7,
        workspace: "destination",
      }),
    );
  });

  it("serializes history mutation targets with anchor", () => {
    const conn = new Connection();
    conn.connect();
    const ws = completeHandshake(MockWebSocket.instances[0]!);

    conn.forkTask(7, "boundary-7");
    expect(JSON.parse(ws.send.mock.calls.at(-1)![0] as string)).toEqual({
      type: "fork_task",
      tid: 7,
      anchor: "boundary-7",
    });

    conn.editMessage(7, "boundary-7", "revised prompt");
    const editRequest = JSON.parse(
      ws.send.mock.calls.at(-1)![0] as string,
    ) as Record<string, unknown>;
    expect(editRequest).toEqual({
      type: "edit_message",
      tid: 7,
      anchor: "boundary-7",
      content: "revised prompt",
    });
    expect(editRequest).not.toHaveProperty("after_" + "uuid");
  });

  it("omits the event budget and window boundary when requesting all history", () => {
    const conn = new Connection();
    conn.connect();
    const ws = completeHandshake(MockWebSocket.instances[0]!);

    conn.requestHistory(7, "", 0, 0);

    expect(ws.send).toHaveBeenCalledOnce();
    expect(JSON.parse(ws.send.mock.calls[0]![0] as string)).toEqual({
      type: "request_history",
      tid: 7,
      workspace: "",
    });
  });

  it.each([undefined, 0, 12])(
    "serializes a resume checkpoint with cursor %s",
    (cursor) => {
      const conn = new Connection();
      conn.connect();
      const ws = completeHandshake(MockWebSocket.instances[0]!);
      const resume = {
        epoch: "0123456789abcdef0123456789abcdef",
        generation: 19,
        length: 4,
        window_start: 2,
        ...(cursor === undefined ? {} : { cursor }),
      };

      conn.requestHistory(7, "local", 20, 0, resume);

      expect(ws.send).toHaveBeenCalledExactlyOnceWith(
        JSON.stringify({
          type: "request_history",
          tid: 7,
          workspace: "local",
          max_events: 20,
          resume,
        }),
      );
    },
  );

  it("forwards a resume header and delta cursor from the socket", () => {
    const conn = new Connection();
    const controls = vi.fn();
    const events = vi.fn();
    conn.onControlMessage = controls;
    conn.onTaskMessage = events;
    conn.connect();
    const ws = completeHandshake(MockWebSocket.instances[0]!);
    controls.mockClear();
    const header = {
      type: "task_history_resume",
      outline: [],
      tid: 7,
      epoch: "0123456789abcdef0123456789abcdef",
      generation: 19,
      from_length: 1,
      history_length: 2,
    };
    const event = {
      type: "item/delta",
      item_id: "x",
      content: "",
      delta_type: "text_delta",
    };
    ws.emitMessage(JSON.stringify(header));
    ws.emitMessage(
      JSON.stringify({ tid: 7, seq: 1, ts: 3, base: 0, cursor: 0, event }),
    );

    expect(controls).toHaveBeenCalledExactlyOnceWith(header);
    expect(events).toHaveBeenCalledExactlyOnceWith(
      7,
      event,
      1,
      3,
      { base: 0 },
      0,
    );
  });

  it("serializes the Send now request with separate item and correlation IDs", () => {
    const conn = new Connection();
    conn.connect();
    const ws = completeHandshake(MockWebSocket.instances[0]!);
    ws.send.mockClear();

    expect(conn.sendNow(7, "queued-item", "send-now-request")).toBe(true);
    expect(ws.send).toHaveBeenCalledOnce();
    expect(JSON.parse(ws.send.mock.calls[0]![0] as string)).toEqual({
      type: "send_now",
      tid: 7,
      item_id: "queued-item",
      correlation_id: "send-now-request",
    });
  });

  describe("undo request serialization", () => {
    function lastSentJson(ws: MockWebSocket): Record<string, unknown> {
      const call = ws.send.mock.calls.at(-1);
      expect(call).toBeDefined();
      return JSON.parse(call![0] as string) as Record<string, unknown>;
    }

    it("serializes correlation without an expected scope for previews", () => {
      const conn = new Connection();
      conn.connect();
      const ws = completeHandshake(MockWebSocket.instances[0]!);

      conn.undoTask(
        7,
        "boundary-7",
        true,
        false,
        false,
        undefined,
        "preview-7",
      );

      const request = lastSentJson(ws);
      expect(request).toEqual({
        type: "undo_task",
        tid: 7,
        anchor: "boundary-7",
        dry_run: true,
        correlation_id: "preview-7",
        revert_conversation: false,
        revert_files: false,
      });
      expect(request).not.toHaveProperty("after_" + "uuid");
      expect(request).not.toHaveProperty("expected_scope");
    });

    it("serializes the expected scope for a confirmation", () => {
      const conn = new Connection();
      conn.connect();
      const ws = completeHandshake(MockWebSocket.instances[0]!);

      conn.undoTask(7, "boundary-7", false, true, false, "scope-3");

      const request = lastSentJson(ws);
      expect(request).toEqual({
        type: "undo_task",
        tid: 7,
        anchor: "boundary-7",
        dry_run: false,
        revert_conversation: true,
        revert_files: false,
        expected_scope: "scope-3",
      });
      expect(request).not.toHaveProperty("after_" + "uuid");
    });

    it("omits the expected scope when none is provided", () => {
      const conn = new Connection();
      conn.connect();
      const ws = completeHandshake(MockWebSocket.instances[0]!);

      conn.undoTask(7, "boundary-7", false, true, false, undefined);

      const request = lastSentJson(ws);
      expect(request).toEqual({
        type: "undo_task",
        tid: 7,
        anchor: "boundary-7",
        dry_run: false,
        revert_conversation: true,
        revert_files: false,
      });
      expect(request).not.toHaveProperty("after_" + "uuid");
      expect(request).not.toHaveProperty("expected_scope");
    });
  });
});
