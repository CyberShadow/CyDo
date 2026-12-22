import { afterEach, expect, it, vi } from "vitest";
import {
  PROTOCOL_FINGERPRINT,
  type AttentionEntry,
} from "../generated/protocol";
import { startAttentionWorker } from "./attentionWorker";
import { parseRelayRequest } from "./relay";

function setup(origin = "https://cydo.test") {
  vi.useFakeTimers();
  const sockets: TestSocket[] = [];
  class TestSocket {
    binaryType = "";
    onclose!: () => void;
    onmessage!: (event: { data: string | ArrayBuffer }) => void;

    constructor(readonly url: string) {
      sockets.push(this);
    }

    close() {
      this.onclose();
    }

    snapshot(
      fingerprint: string = PROTOCOL_FINGERPRINT,
      binary = false,
      tasks: AttentionEntry[] = [],
    ) {
      const text = JSON.stringify({
        type: "attention_snapshot",
        protocol_fingerprint: fingerprint,
        tasks,
      });
      this.onmessage({
        data: binary ? new TextEncoder().encode(text).buffer : text,
      });
    }

    attention(needsAttention: boolean) {
      this.onmessage({
        data: JSON.stringify({
          type: "task_attention",
          tid: 7,
          needsAttention,
          title: "Review",
          notificationBody: "Reply",
          project: null,
        }),
      });
    }
  }

  const fetch = vi
    .fn<typeof globalThis.fetch>()
    .mockImplementation(() => Promise.resolve(Response.json("closed")));
  const error = vi.spyOn(console, "error").mockImplementation(() => {});
  const closeWorker = vi.fn();
  vi.stubGlobal("self", { close: closeWorker });
  vi.stubGlobal("WebSocket", TestSocket);
  vi.stubGlobal("fetch", fetch);
  startAttentionWorker(origin);
  return { sockets, socket: sockets[0]!, fetch, error, closeWorker };
}

function relayRequest(options: RequestInit | undefined) {
  const body = options?.body;
  if (typeof body !== "string") throw new Error("Missing JSON relay body");
  return parseRelayRequest(JSON.parse(body));
}

afterEach(() => {
  vi.useRealTimers();
  vi.unstubAllGlobals();
  vi.restoreAllMocks();
});

it.each([
  ["http://cydo.test", "ws://cydo.test"],
  ["https://cydo.test", "wss://cydo.test"],
])(
  "opens the attention feed at %s and relays a binary snapshot",
  async (origin, socketOrigin) => {
    const { socket, fetch } = setup(origin);
    expect(socket.url).toBe(`${socketOrigin}/_/ws?feed=attention`);
    expect(socket.binaryType).toBe("arraybuffer");
    socket.snapshot(PROTOCOL_FINGERPRINT, true);
    await vi.advanceTimersByTimeAsync(0);
    expect(fetch).toHaveBeenCalledExactlyOnceWith("/_/notification-relay", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ type: "reconcile", tids: [] }),
    });
  },
);

it("serializes relay requests in feed order", async () => {
  const { socket, fetch } = setup();
  let resolve!: (response: Response) => void;
  const promise = new Promise<Response>((complete) => {
    resolve = complete;
  });
  fetch.mockReturnValueOnce(promise);
  socket.snapshot();
  socket.attention(true);
  socket.attention(false);
  await vi.advanceTimersByTimeAsync(0);
  expect(fetch).toHaveBeenCalledOnce();
  resolve(Response.json("closed"));
  await vi.advanceTimersByTimeAsync(0);
  expect(fetch.mock.calls.map(([, options]) => relayRequest(options))).toEqual([
    { type: "reconcile", tids: [] },
    {
      type: "show",
      task: { tid: 7, title: "Review", body: "Reply", project: null },
    },
    { type: "dismiss", tid: 7 },
  ]);
});

it("logs a relay 404 as not intercepted", async () => {
  const { socket, fetch, error } = setup();
  fetch.mockResolvedValueOnce(new Response("missing", { status: 404 }));
  socket.snapshot();
  await vi.advanceTimersByTimeAsync(0);
  expect(error).toHaveBeenCalledExactlyOnceWith(
    expect.any(String),
    { type: "reconcile", tids: [] },
    new Error("relay not intercepted (404): missing"),
  );
});

it.each(["{", '{"type":"unrecognized"}'])(
  "logs bad frame %s and keeps tracking attention",
  async (data) => {
    const { socket, fetch, error } = setup();
    socket.snapshot();
    socket.attention(true);
    socket.onmessage({ data });
    socket.attention(true);
    socket.attention(false);
    await vi.advanceTimersByTimeAsync(0);
    expect(error).toHaveBeenCalledExactlyOnceWith(
      expect.any(String),
      data,
      expect.any(Error),
    );
    expect(
      fetch.mock.calls.map(([, options]) => relayRequest(options).type),
    ).toEqual(["reconcile", "show", "dismiss"]);
  },
);

it("waits for a successful status response before reconnecting", async () => {
  const { socket, sockets, fetch } = setup("http://cydo.test:3940");
  let resolve!: (response: Response) => void;
  fetch.mockReturnValueOnce(
    new Promise<Response>((complete) => {
      resolve = complete;
    }),
  );

  socket.close();
  await vi.advanceTimersByTimeAsync(999);
  expect(fetch).not.toHaveBeenCalled();
  expect(sockets).toHaveLength(1);
  await vi.advanceTimersByTimeAsync(1);
  expect(fetch).toHaveBeenCalledExactlyOnceWith(
    "http://cydo.test:3940/_/auth/status",
    { cache: "no-store" },
  );
  expect(sockets).toHaveLength(1);

  resolve(new Response(null, { status: 204 }));
  await vi.advanceTimersByTimeAsync(0);
  expect(sockets).toHaveLength(2);
  expect(sockets[1]!.url).toBe(socket.url);
});

it("backs off to ten seconds on HTTP and network failures and then reconnects", async () => {
  const { socket, sockets, fetch, closeWorker } = setup();
  fetch
    .mockResolvedValueOnce(new Response(null, { status: 503 }))
    .mockRejectedValueOnce(new TypeError("Failed to fetch"))
    .mockImplementation(() =>
      Promise.resolve(new Response(null, { status: 503 })),
    );
  socket.close();

  for (const [index, delay] of [
    1000, 2000, 4000, 8000, 10_000, 10_000,
  ].entries()) {
    await vi.advanceTimersByTimeAsync(delay - 1);
    expect(fetch).toHaveBeenCalledTimes(index);
    await vi.advanceTimersByTimeAsync(1);
    expect(fetch).toHaveBeenCalledTimes(index + 1);
    expect(sockets).toHaveLength(1);
  }
  expect(closeWorker).not.toHaveBeenCalled();

  fetch.mockResolvedValueOnce(new Response(null, { status: 204 }));
  await vi.advanceTimersByTimeAsync(10_000);
  expect(fetch).toHaveBeenCalledTimes(7);
  expect(sockets).toHaveLength(2);
});

it("shows attention gained while the worker is waiting for a successful probe", async () => {
  const { socket, sockets, fetch } = setup();
  socket.snapshot();
  await vi.advanceTimersByTimeAsync(0);
  fetch.mockClear();
  fetch
    .mockResolvedValueOnce(new Response(null, { status: 503 }))
    .mockResolvedValueOnce(new Response(null, { status: 204 }));

  socket.close();
  await vi.advanceTimersByTimeAsync(1000);
  expect(sockets).toHaveLength(1);
  await vi.advanceTimersByTimeAsync(2000);
  expect(sockets).toHaveLength(2);

  sockets[1]!.snapshot(PROTOCOL_FINGERPRINT, false, [
    { tid: 7, title: "Review", notificationBody: "Reply", project: null },
  ]);
  await vi.advanceTimersByTimeAsync(0);
  expect(
    fetch.mock.calls
      .filter(([url]) => url === "/_/notification-relay")
      .map(([, options]) => relayRequest(options)),
  ).toEqual([
    {
      type: "show",
      task: { tid: 7, title: "Review", body: "Reply", project: null },
    },
    { type: "reconcile", tids: [7] },
  ]);
});

it("resets the reconnect delay only after a valid snapshot", async () => {
  const { socket, sockets, fetch } = setup();
  socket.close();
  await vi.advanceTimersByTimeAsync(1000);
  expect(sockets).toHaveLength(2);
  fetch.mockClear();

  sockets[1]!.onmessage({
    data: JSON.stringify({
      type: "attention_snapshot",
      protocol_fingerprint: PROTOCOL_FINGERPRINT,
      tasks: null,
    }),
  });
  sockets[1]!.close();
  await vi.advanceTimersByTimeAsync(1999);
  expect(fetch).not.toHaveBeenCalled();
  expect(sockets).toHaveLength(2);
  await vi.advanceTimersByTimeAsync(1);
  expect(sockets).toHaveLength(3);

  sockets[2]!.snapshot();
  await vi.advanceTimersByTimeAsync(0);
  expect(fetch).toHaveBeenLastCalledWith(
    "/_/notification-relay",
    expect.objectContaining({ method: "POST" }),
  );
  fetch.mockClear();

  sockets[2]!.close();
  await vi.advanceTimersByTimeAsync(999);
  expect(fetch).not.toHaveBeenCalled();
  await vi.advanceTimersByTimeAsync(1);
  expect(fetch).toHaveBeenCalledExactlyOnceWith(
    "https://cydo.test/_/auth/status",
    { cache: "no-store" },
  );
  expect(sockets).toHaveLength(4);
});

it("closes on a 401 and allows a fresh worker to track attention", async () => {
  const { socket, sockets, fetch, closeWorker } = setup();
  fetch.mockResolvedValueOnce(new Response(null, { status: 401 }));
  socket.close();
  await vi.advanceTimersByTimeAsync(1000);
  expect(fetch).toHaveBeenCalledOnce();
  expect(closeWorker).toHaveBeenCalledOnce();
  expect(sockets).toHaveLength(1);

  await vi.advanceTimersByTimeAsync(60_000);
  expect(fetch).toHaveBeenCalledOnce();
  expect(closeWorker).toHaveBeenCalledOnce();
  expect(sockets).toHaveLength(1);

  fetch.mockClear();
  startAttentionWorker("https://cydo.test");
  expect(sockets).toHaveLength(2);
  sockets[1]!.snapshot();
  await vi.advanceTimersByTimeAsync(0);
  expect(fetch).toHaveBeenCalledExactlyOnceWith(
    "/_/notification-relay",
    expect.objectContaining({ method: "POST" }),
  );
  expect(closeWorker).toHaveBeenCalledOnce();
});

it.each([
  { protocol_fingerprint: "incompatible", tasks: [] },
  { protocol_fingerprint: 12, tasks: [] },
  { tasks: [] },
  { tids: [7] },
])(
  "stops the feed on incompatible snapshot %j without reconnecting",
  async (snapshot) => {
    const { socket, sockets, fetch, error, closeWorker } = setup();
    const close = vi.spyOn(socket, "close");
    socket.onmessage({
      data: JSON.stringify({ type: "attention_snapshot", ...snapshot }),
    });
    await vi.advanceTimersByTimeAsync(60_000);
    expect(close).toHaveBeenCalledOnce();
    expect(error).toHaveBeenCalledWith(
      expect.stringContaining("fingerprint mismatch"),
    );
    expect(fetch).not.toHaveBeenCalled();
    expect(sockets).toHaveLength(1);
    expect(closeWorker).not.toHaveBeenCalled();
  },
);

it("logs invalid UTF-8 inside a title without changing attention", async () => {
  const { socket, fetch, error } = setup();
  socket.snapshot();
  const bytes = new TextEncoder().encode(
    JSON.stringify({
      type: "task_attention",
      tid: 7,
      needsAttention: true,
      title: "INVALID",
      notificationBody: "",
      project: null,
    }),
  );
  bytes[bytes.indexOf("I".charCodeAt(0))] = 0xff;
  socket.onmessage({ data: bytes.buffer });
  await vi.advanceTimersByTimeAsync(0);
  expect(fetch).toHaveBeenCalledOnce();
  expect(error).toHaveBeenCalledExactlyOnceWith(
    "[CyDo] invalid notification attention frame",
    { lossyUtf8: new TextDecoder().decode(bytes) },
    expect.any(Error),
  );
  socket.attention(true);
  await vi.advanceTimersByTimeAsync(0);
  expect(fetch).toHaveBeenCalledTimes(2);
});
