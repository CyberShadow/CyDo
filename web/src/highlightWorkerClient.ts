import type { ShikiTheme } from "./highlightEngine";
import type { TokenReply, TokenRequest } from "./highlightWorkerServer";

interface PendingRequest {
  request: TokenRequest;
  signal: AbortSignal | undefined;
  finish: (tokens: TokenReply["tokens"]) => void;
}

type TokenPort = Pick<EventTarget, "addEventListener"> & {
  postMessage: (request: TokenRequest) => void;
};

export function createWorkerTokenizer(port: TokenPort) {
  const queue = new Set<PendingRequest>();
  let inFlight: PendingRequest | undefined;
  let nextId = 0;
  let failed = false;

  function sendNext() {
    if (inFlight) return;
    const pending = queue.values().next().value;
    if (!pending) return;
    queue.delete(pending);
    inFlight = pending;
    port.postMessage(pending.request);
  }

  port.addEventListener("message", (event) => {
    const reply = (event as MessageEvent<TokenReply>).data;
    const pending = inFlight;
    if (pending?.request.id !== reply.id) return;
    inFlight = undefined;
    if (!pending.signal?.aborted) pending.finish(reply.tokens);
    sendNext();
  });

  function fail(event: Event) {
    if (failed) return;
    failed = true;
    console.warn("Shiki: highlighting worker failed", event);
    inFlight?.finish(null);
    inFlight = undefined;
    for (const pending of queue) pending.finish(null);
    queue.clear();
  }

  port.addEventListener("error", fail);
  port.addEventListener("messageerror", fail);

  function tokenize(
    code: string,
    lang: string,
    theme: ShikiTheme = "github-dark",
    signal?: AbortSignal,
  ): Promise<TokenReply["tokens"]> {
    if (failed) return Promise.resolve(null);
    // eslint-disable-next-line @typescript-eslint/prefer-promise-reject-errors -- Abort reasons can be any value.
    if (signal?.aborted) return Promise.reject(signal.reason);
    return new Promise((resolve, reject) => {
      const pending: PendingRequest = {
        request: { id: nextId++, code, lang, theme },
        signal,
        finish(tokens) {
          signal?.removeEventListener("abort", abort);
          resolve(tokens);
        },
      };
      function abort() {
        queue.delete(pending);
        // eslint-disable-next-line @typescript-eslint/prefer-promise-reject-errors -- Preserve the abort reason.
        reject(signal!.reason);
      }
      signal?.addEventListener("abort", abort, { once: true });
      queue.add(pending);
      sendNext();
    });
  }

  return { tokenize };
}
