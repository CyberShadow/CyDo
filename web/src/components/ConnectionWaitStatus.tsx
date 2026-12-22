import { useEffect, useReducer } from "preact/hooks";
import type { ConnectionStage, ConnectionWait } from "../connection";
import type { Notice } from "../protocol";
import { formatDuration } from "../time";
import { NoticeBar } from "./NoticeBar";

const ELAPSED_SHOWN_AFTER_SECONDS = 3;

const OPENING = "Server is up, opening the live connection…";

const STAGE_TEXT: Record<ConnectionStage, string> = {
  connecting: "Connecting…",
  reading: "Reading the saved task list…",
  unreachable: "Server not reachable, retrying…",
  opening: OPENING,
  delayed: OPENING,
};

// For stages whose full text does not fit a phone's task bar.
const STAGE_SHORT_TEXT: Partial<Record<ConnectionStage, string>> = {
  opening: "Opening connection…",
  delayed: "Opening connection…",
};

const DELAY_NOTICE: Record<string, Notice> = {
  connection_delayed: {
    level: "warning",
    description:
      "CyDo is reachable, but the live connection is taking a long time to open.",
    impact:
      "The network may be slow, or another CyDo tab may be holding up the connection. Closing other CyDo tabs can help.",
  },
};

/**
 * The elapsed time, with a leading space, once the wait is a few seconds long.
 * Re-renders only the calling component each second.
 */
function useElapsed(wait: ConnectionWait | null): string {
  const [, tick] = useReducer((count: number) => count + 1, 0);
  useEffect(() => {
    const timer = setInterval(() => {
      tick(undefined);
    }, 1000);
    return () => {
      clearInterval(timer);
    };
  }, []);
  // No wait: the handshake is done and the workspace list is still to come.
  const seconds = wait
    ? Math.floor((performance.now() - wait.since) / 1000)
    : 0;
  return seconds >= ELAPSED_SHOWN_AFTER_SECONDS
    ? ` ${formatDuration(seconds)}`
    : "";
}

export function ConnectionWaitStatus({
  wait,
}: {
  wait: ConnectionWait | null;
}) {
  const elapsed = useElapsed(wait);
  return (
    <>
      <span class="connection-stage">
        {STAGE_TEXT[wait?.stage ?? "connecting"]}
        {elapsed}
      </span>
      {wait?.stage === "delayed" && <NoticeBar notices={DELAY_NOTICE} />}
    </>
  );
}

/** The wait in the task bar's title slot. The time stays out of the title. */
export function ConnectionWaitTitle({ wait }: { wait: ConnectionWait }) {
  const elapsed = useElapsed(wait);
  const full = STAGE_TEXT[wait.stage];
  const short = STAGE_SHORT_TEXT[wait.stage];
  return (
    <span class="task-bar-title task-bar-wait" title={full}>
      {short ? (
        <>
          <span class="task-bar-wait-full">{full}</span>
          <span class="task-bar-wait-short">{short}</span>
        </>
      ) : (
        full
      )}
      {elapsed}
    </span>
  );
}
