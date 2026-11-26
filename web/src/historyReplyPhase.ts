interface HistoryReplyPhase {
  outstanding: number;
  started: boolean;
}

export function assertHistoryReplyPhase(
  reply: "start" | "end" | "error",
  phase: HistoryReplyPhase | undefined,
  tid?: number,
): asserts phase is HistoryReplyPhase {
  if (phase && phase.outstanding > 0 && phase.started === (reply === "end"))
    return;
  const task = tid === undefined ? "" : ` for tid ${tid}`;
  throw new Error(`Unexpected history ${reply}${task}`);
}
