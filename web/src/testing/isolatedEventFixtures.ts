import type { Connection } from "../connection";
import type { AgnosticEvent } from "../protocol";
import { replayReferenceRecorder } from "./replayReferences";

export function deliverFixtureEvent(
  onTaskMessage: Connection["onTaskMessage"],
  ...[tid, event, seq, ts, refs]: Parameters<
    NonNullable<Connection["onTaskMessage"]>
  >
): void {
  onTaskMessage?.(tid, event, seq, ts, refs);
}

// Give hand-authored integration streams the same references as replayStream.
export function fixtureEventStream(driver?: string) {
  const recorder = replayReferenceRecorder(driver);
  let nextSeq = 0;
  return (event: AgnosticEvent, seq = nextSeq) => {
    nextSeq = seq + 1;
    return [event, seq, undefined, recorder.emit(event, seq)] as const;
  };
}
