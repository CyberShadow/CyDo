import type { AgnosticEvent, HistoryBoundary } from "./protocol";
import type { DisplayMessage } from "./types";

type MessageHistoryBoundary = Pick<
  HistoryBoundary,
  "anchor" | "kind" | "checkpoint_uuid"
>;

/** The history boundary a message carries, when exactly one of its events
 *  has one. */
export function historyBoundaryOf(
  msg: DisplayMessage,
  replacementEvents: Map<number, AgnosticEvent>,
): MessageHistoryBoundary | undefined {
  const seqs =
    msg.seq == null ? [] : Array.isArray(msg.seq) ? msg.seq : [msg.seq];
  const boundaries = seqs
    .map((seq) => replacementEvents.get(seq))
    .filter(
      (event) =>
        (event?.type === "item/started" || event?.type === "turn/stop") &&
        event.history_boundary,
    );
  return boundaries.length === 1
    ? (boundaries[0] as { history_boundary: MessageHistoryBoundary })
        .history_boundary
    : undefined;
}

export function nativeUuidAmbiguousOf(
  msg: DisplayMessage,
  replacementEvents: Map<number, AgnosticEvent>,
): boolean {
  const seqs =
    msg.seq == null ? [] : Array.isArray(msg.seq) ? msg.seq : [msg.seq];
  return seqs.some((seq) => {
    const event = replacementEvents.get(seq);
    return (
      event?.type === "item/started" &&
      event.item_type === "user_message" &&
      event.native_uuid_ambiguous === true
    );
  });
}
