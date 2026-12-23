/**
 * Fetches the capacity evidence of one plan limit and fits it in a worker.
 * The last complete fit of each limit is kept while the caller is mounted.
 */
import { useEffect, useMemo, useRef, useState } from "preact/hooks";
import type {
  AgentUsageMessage,
  UsageCapacityResponse,
} from "./generated/protocol";
import { serverEndpoints } from "./serverEndpoints";
import { startCapacityFit } from "./usageCapacity/capacityFitClient";
import type { CapacityResult } from "./usageCapacity/types";
import { failedView, utcOffsets, type CapacityView } from "./usageCapacityData";

/** After a failed request, live messages do not retry it for this long. */
const RETRY_AFTER_S = 60;
/** No recorded usage is older than this. */
const HISTORY_START = Date.UTC(2020, 0, 1) / 1000;

interface Selection {
  account: string;
  row: string;
}

/** A complete fit and the evidence it read. */
interface CompleteFit {
  evidence: string;
  result: CapacityResult;
}

interface Shown {
  view: CapacityView | undefined;
  requestFailed: boolean;
}

/** Keeps one limit's evidence and fit current until it is stopped. */
function watchCapacity(
  { account, row }: Selection,
  complete: Map<string, CompleteFit>,
  show: (shown: Shown) => void,
) {
  const limit = JSON.stringify([account, row]);
  const controller = new AbortController();
  /** When a message may ask, in Unix seconds; never while a request is pending. */
  let due = Infinity;
  /** When the last message since the last request arrived. */
  let heard = 0;
  /** What the current view was fitted from; `to` and `next` are not part of it. */
  let evidence = complete.get(limit)?.evidence;
  let stopFit = () => {};
  let shown: Shown = {
    view: complete.get(limit)?.result,
    requestFailed: false,
  };
  const update = (change: Partial<Shown>) => {
    shown = { ...shown, ...change };
    show(shown);
  };

  function ask() {
    due = Infinity;
    heard = 0;
    update({ requestFailed: false });
    const params = new URLSearchParams({
      account,
      row,
      utcOffsets: utcOffsets(
        HISTORY_START,
        Math.floor(Date.now() / 1000) + 2 * 86_400,
      ),
    });
    fetch(`${serverEndpoints.usageCapacity}?${params}`, {
      signal: controller.signal,
    })
      .then((response) => {
        if (!response.ok) throw new Error();
        return response.json() as Promise<UsageCapacityResponse>;
      })
      .then(
        (data) => {
          if (controller.signal.aborted) return;
          fit(data);
          due = data.next;
          askIfDue();
        },
        () => {
          if (controller.signal.aborted) return;
          due = Date.now() / 1000 + RETRY_AFTER_S;
          update({ requestFailed: true });
        },
      );
  }
  function askIfDue() {
    if (heard >= due) ask();
  }

  function fit(data: UsageCapacityResponse) {
    const received = JSON.stringify([data.row, data.siblings]);
    if (received === evidence) return;
    evidence = received;
    stopFit();
    update({ view: complete.get(limit)?.result });
    stopFit = startCapacityFit(data, {
      level: (view) => {
        update({ view });
      },
      bands: (result) => {
        complete.set(limit, { evidence: received, result });
        update({ view: result });
      },
      error: (error) => {
        console.error(error);
        update({ view: failedView(data) });
      },
    });
  }

  ask();
  return {
    message: () => {
      heard = Date.now() / 1000;
      askIfDue();
    },
    stop: () => {
      controller.abort();
      stopFit();
    },
  };
}

export function useUsageCapacity(
  account: string,
  row: string | undefined,
  live: Record<string, AgentUsageMessage>,
): Shown {
  // A new object each time a limit is chosen, also when returning to one.
  const selection = useMemo(
    () => (row === undefined ? undefined : { account, row }),
    [account, row],
  );
  const complete = useRef(new Map<string, CompleteFit>());
  const [current, setCurrent] = useState<Shown & { selection: Selection }>();
  const watch = useRef<ReturnType<typeof watchCapacity>>();

  // `live` changes with every message. This runs before a watch starts, so
  // what was received earlier does not count.
  useEffect(() => {
    watch.current?.message();
  }, [live]);
  useEffect(() => {
    if (!selection) return;
    const started = watchCapacity(selection, complete.current, (shown) => {
      setCurrent({ ...shown, selection });
    });
    watch.current = started;
    return () => {
      started.stop();
      watch.current = undefined;
    };
  }, [selection]);

  if (selection && current?.selection === selection) return current;
  return {
    view:
      selection && complete.current.get(JSON.stringify([account, row]))?.result,
    requestFailed: false,
  };
}
