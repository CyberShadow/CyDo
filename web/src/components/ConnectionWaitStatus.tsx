import { useEffect, useReducer } from "preact/hooks";
import type { ConnectionStage, ConnectionWait } from "../connection";
import type { Notice } from "../protocol";
import { formatDuration } from "../time";
import { NoticeBar } from "./NoticeBar";

const ELAPSED_SHOWN_AFTER_SECONDS = 3;

const OPENING = "Server is up, opening the live connection…";

const STAGE_TEXT: Record<ConnectionStage, string> = {
  connecting: "Connecting…",
  unreachable: "Server not reachable, retrying…",
  opening: OPENING,
  delayed: OPENING,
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

/** The ticking state lives here so that it re-renders nothing else. */
export function ConnectionWaitStatus({
  wait,
}: {
  wait: ConnectionWait | null;
}) {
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
  return (
    <>
      <span class="connection-stage">
        {STAGE_TEXT[wait?.stage ?? "connecting"]}
        {seconds >= ELAPSED_SHOWN_AFTER_SECONDS &&
          ` ${formatDuration(seconds)}`}
      </span>
      {wait?.stage === "delayed" && <NoticeBar notices={DELAY_NOTICE} />}
    </>
  );
}
