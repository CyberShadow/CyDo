import type { UsageCapacityResponse } from "../generated/protocol";
import { fitCapacity } from "./capacityFit";
import type { CapacityResult } from "./types";

/** First the level, then the same result with its ranges. */
export interface CapacityFitReply {
  type: "level" | "bands";
  result: CapacityResult;
}

export function serveCapacityFit(port: {
  onmessage: ((event: MessageEvent<UsageCapacityResponse>) => void) | null;
  postMessage: (reply: CapacityFitReply) => void;
}) {
  port.onmessage = ({ data }) => {
    const { result, bands } = fitCapacity(data);
    port.postMessage({ type: "level", result });
    port.postMessage({ type: "bands", result: bands() });
  };
}
