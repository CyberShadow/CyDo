// Use this helper for every Node-side test socket to avoid undici's
// permessage-deflate close race (flaky-test ledger 7ab).
interface Dispatcher {
  dispatch(
    options: { headers?: Record<string, string> },
    handler: unknown,
  ): boolean;
}

const globalDispatcherKey = Symbol.for("undici.globalDispatcher.1");

export const noDeflateDispatcher: Dispatcher = {
  dispatch(options, handler) {
    if (
      !options.headers ||
      Object.getPrototypeOf(options.headers) !== Object.prototype ||
      !Object.hasOwn(options.headers, "sec-websocket-extensions")
    ) {
      throw new Error(
        "undici's WebSocket upgrade request header shape changed",
      );
    }
    const { "sec-websocket-extensions": offer, ...headers } = options.headers;
    const inner = (
      globalThis as typeof globalThis & { [globalDispatcherKey]?: Dispatcher }
    )[globalDispatcherKey];
    if (!inner) throw new Error("undici's global dispatcher is missing");
    return inner.dispatch({ ...options, headers }, handler);
  },
};

export function openNodeWebSocket(url: string | URL): WebSocket {
  return new WebSocket(url, {
    dispatcher: noDeflateDispatcher,
  } as unknown as string[]);
}
