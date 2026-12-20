import type { HarnessClient } from "../../web/src/headless/client";
import type { AgentType } from "./agent";

const trailingContextUsage: ReadonlySet<AgentType> = new Set([
  "claude",
  "copilot",
  "pi",
  "opencode",
]);

// Wait before capturing root-task history after a completed turn. Use the
// wire event so a measurement with unknown occupancy also settles history.
export async function waitForSettledTurnHistory(
  client: HarnessClient,
  tid: number,
  agentType: AgentType,
) {
  if (!trailingContextUsage.has(agentType)) {
    await client.waitForTurnIdle(tid);
    return;
  }

  await client.waitFor(
    `task ${tid} publishes context usage after its result and goes idle`,
    () => {
      if (client.tasks.get(tid)?.isProcessing !== false) return false;

      let usageSeq: number | undefined;
      for (let index = client.frames.length - 1; index >= 0; index--) {
        const frame = client.frames[index]!;
        if (!("event" in frame) || frame.tid !== tid) continue;
        if (frame.event.type === "session/context_usage")
          usageSeq ??= frame.seq;
        if (frame.event.type === "turn/result")
          return (
            frame.seq !== undefined &&
            usageSeq !== undefined &&
            usageSeq > frame.seq
          );
      }
      return false;
    },
  );
}
