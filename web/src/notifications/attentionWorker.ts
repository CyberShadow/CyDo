import {
  nextReconnectProbeDelay,
  RECONNECT_PROBE_INITIAL_MS,
} from "../reconnectPolicy";
import { serverEndpoints } from "../serverEndpoints";
import { AttentionTracker } from "./attentionTracker";
import {
  notificationRelayPath,
  parseRelayResponse,
  type RelayRequest,
} from "./relay";

export function startAttentionWorker(origin: string) {
  const url = new URL(serverEndpoints.ws, origin);
  url.protocol = url.protocol === "https:" ? "wss:" : "ws:";
  url.searchParams.set("feed", "attention");
  const statusUrl = new URL(serverEndpoints.authStatus, origin).href;
  const tracker = new AttentionTracker();
  const decoder = new TextDecoder("utf-8", { fatal: true });
  let stopped = false;
  let probeDelay = RECONNECT_PROBE_INITIAL_MS;
  let relayQueue = Promise.resolve();

  function enqueue(request: RelayRequest) {
    relayQueue = relayQueue.then(async () => {
      try {
        const response = await fetch(notificationRelayPath, {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify(request),
        });
        const body = await response.text();
        if (!response.ok) {
          const message =
            response.status === 404 || response.status === 403
              ? "relay not intercepted"
              : "relay returned an error";
          throw new Error(`${message} (${response.status}): ${body}`);
        }
        try {
          parseRelayResponse(JSON.parse(body));
        } catch (error) {
          throw new Error(`Invalid notification relay response: ${body}`, {
            cause: error,
          });
        }
      } catch (error) {
        console.error("[CyDo] notification relay failed", request, error);
      }
    });
  }

  function scheduleProbe() {
    setTimeout(() => {
      void fetch(statusUrl, { cache: "no-store" }).then((response) => {
        if (response.status === 401) self.close();
        else if (response.ok) connect();
        else scheduleProbe();
      }, scheduleProbe);
    }, probeDelay);
    probeDelay = nextReconnectProbeDelay(probeDelay);
  }

  function connect() {
    const socket = new WebSocket(url.href);
    socket.binaryType = "arraybuffer";
    socket.onclose = () => {
      if (!stopped) scheduleProbe();
    };
    socket.onerror = () => {
      socket.close();
    };
    socket.onmessage = ({ data }: MessageEvent<string | ArrayBuffer>) => {
      let text: string | undefined;
      try {
        text = typeof data === "string" ? data : decoder.decode(data);
        const result = tracker.accept(JSON.parse(text));
        if (result === "stop") {
          stopped = true;
          console.error(
            "[CyDo] notification attention protocol fingerprint mismatch",
          );
          socket.close();
          return;
        }
        if (result.at(-1)?.type === "reconcile")
          probeDelay = RECONNECT_PROBE_INITIAL_MS;
        for (const request of result) enqueue(request);
      } catch (error) {
        console.error(
          "[CyDo] invalid notification attention frame",
          text ?? { lossyUtf8: new TextDecoder().decode(data as ArrayBuffer) },
          error,
        );
      }
    };
  }

  connect();
}

if (typeof self !== "undefined" && typeof document === "undefined")
  startAttentionWorker(location.origin);
