import type { Connection } from "../connection";
import type { HistoryReferences } from "../frameDispatch";
import { isUserEcho } from "../historyReferenceTargets";
import type { TaskModel } from "../headless/taskModel";
import type { AgnosticEvent } from "../protocol";
import { reduceMessage, reduceMessageIn } from "../sessionReducer";
import { reduceTaskEvent } from "../taskFrames";
import { replayReferenceRecorder } from "./replayReferences";

// Isolated presentation and reconciliation tests do not model stored user
// predecessors. Use the wire's explicit no-predecessor value for those events.
// Sequenced replay fixtures with stored owners use the reference recorder.
export function isolatedUserReferences(
  event: AgnosticEvent,
  refs?: HistoryReferences,
): HistoryReferences | undefined {
  if (
    refs?.base === undefined &&
    (isUserEcho(event) || event.type === "user_message/consumed")
  )
    return { ...refs, base: null };
  return refs;
}

export const reduceFixtureMessage: typeof reduceMessage = (
  state,
  event,
  seq,
  ts,
  refs,
) => reduceMessage(state, event, seq, ts, isolatedUserReferences(event, refs));

export const reduceFixtureMessageIn: typeof reduceMessageIn = (
  batch,
  state,
  event,
  seq,
  ts,
  refs,
) =>
  reduceMessageIn(
    batch,
    state,
    event,
    seq,
    ts,
    isolatedUserReferences(event, refs),
  );

export const reduceFixtureTaskEvent: typeof reduceTaskEvent = (
  state,
  event,
  seq,
  ts,
  refs,
) =>
  reduceTaskEvent(state, event, seq, ts, isolatedUserReferences(event, refs));

export function applyFixtureEvent(
  model: TaskModel,
  ...[tid, event, seq, ts, refs]: Parameters<TaskModel["applyEvent"]>
): void {
  model.applyEvent(tid, event, seq, ts, isolatedUserReferences(event, refs));
}

export function deliverFixtureEvent(
  onTaskMessage: Connection["onTaskMessage"],
  ...[tid, event, seq, ts, refs]: Parameters<
    NonNullable<Connection["onTaskMessage"]>
  >
): void {
  onTaskMessage?.(tid, event, seq, ts, isolatedUserReferences(event, refs));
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
