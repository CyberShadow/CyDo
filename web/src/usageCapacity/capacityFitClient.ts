/**
 * Runs one capacity fit in its own worker. Terminating it is how a fit is
 * cancelled.
 */
import type { UsageCapacityResponse } from "../generated/protocol";
import type { CapacityFitReply } from "./capacityFitWorkerServer";
import type { CapacityResult } from "./types";

export interface CapacityFitHandlers {
  /** The level and day values; the fit's ranges are still null. */
  level: (result: CapacityResult) => void;
  /** The complete result. */
  bands: (result: CapacityResult) => void;
  error: (error: Error) => void;
}

export type CapacityFitWorker = Pick<
  Worker,
  "addEventListener" | "removeEventListener" | "terminate"
> & { postMessage: (response: UsageCapacityResponse) => void };

function createWorker(): CapacityFitWorker {
  return new Worker(new URL("./capacityFit.worker.ts", import.meta.url), {
    type: "module",
  });
}

/** Returns the function that terminates the fit; no handler runs after it. */
export function startCapacityFit(
  response: UsageCapacityResponse,
  handlers: CapacityFitHandlers,
  worker: CapacityFitWorker = createWorker(),
): () => void {
  function message(event: Event) {
    const { type, result } = (event as MessageEvent<CapacityFitReply>).data;
    if (type === "bands") terminate();
    handlers[type](result);
  }
  function fail(event: Event) {
    terminate();
    const detail = (event as Partial<ErrorEvent>).message;
    handlers.error(
      new Error(
        detail
          ? `Capacity fit failed: ${detail}`
          : "Capacity fit worker failed",
      ),
    );
  }
  function terminate() {
    worker.removeEventListener("message", message);
    worker.removeEventListener("error", fail);
    worker.removeEventListener("messageerror", fail);
    worker.terminate();
  }
  worker.addEventListener("message", message);
  worker.addEventListener("error", fail);
  worker.addEventListener("messageerror", fail);
  worker.postMessage(response);
  return terminate;
}
