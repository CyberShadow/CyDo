import { beginTaskHistoryReplay } from "./historyReplayReset";
import { expect, it } from "vitest";
import {
  reduceTaskEvent,
  applyTaskControl,
  reduceUnconfirmedUserMessage,
  insertOptimisticUserInput,
} from "./taskFrames";
import type { ItemStartedEvent } from "./protocol";
import { makeTaskState } from "./types";

it.each(["receipt", "duplicate"] as const)(
  "reconciles a Codex clientId after explicit browser settlement by %s",
  (disposition) => {
    const browserNonce = "browser-domain";
    const correlationId = "d0950749-810e-4d37-bc7c-80b26653d79b";
    const content = [{ type: "text" as const, text: "same text" }];
    const active = insertOptimisticUserInput(
      {
        ...makeTaskState(1),
        driver: "codex",
        historyLoaded: true,
        historyWindowStart: 4,
      },
      { id: "local", nonce: browserNonce, content },
    );
    const reset = applyTaskControl(active, {
      type: "task_reload",
      tid: 1,
      reason: "exit",
    });
    const start = beginTaskHistoryReplay(reset, {
      type: "task_history_start",
      outline: [],
      tid: 1,
      total: 1,
      window_start: 9,
      history_length: 10,
      user_before_window: true,
      epoch: "test-epoch",
      generation: 1,
    });
    const echo: ItemStartedEvent = {
      type: "item/started",
      item_type: "user_message",
      item_id: "native-id",
      correlation_id: correlationId,
      is_replay: true,
      content,
    };
    const replay = (event: ItemStartedEvent) => ({
      ...reduceTaskEvent(start, event, 9, undefined, { base: null }),
      historyLoaded: true,
    });
    const settle = (
      task: ReturnType<typeof makeTaskState>,
      base: number | null,
    ) =>
      disposition === "duplicate"
        ? applyTaskControl(task, {
            type: "cydo/submission_duplicate",
            tid: 1,
            browser_nonce: browserNonce,
            correlation_id: correlationId,
          })
        : reduceUnconfirmedUserMessage(
            task,
            echo,
            browserNonce,
            undefined,
            true,
            base === null ? 9 : 10,
            correlationId,
            base,
          );

    const unmatched = replay(echo);
    expect(unmatched.messages[0]).toMatchObject({ id: "local", ackState: 4 });
    const matched = settle(unmatched, 9);
    expect(matched.messages).toMatchObject([
      { correlationId, rawSource: echo },
    ]);
    expect(matched.messages[0]?.ackState).toBeUndefined();
    expect(matched.recoveredDrafts).toEqual([]);

    if (disposition === "receipt") {
      const settledFirst = settle(active, null);
      expect(settledFirst.messages).toMatchObject([
        { correlationId, seq: 9, originSeq: 9 },
      ]);
      const storedId = settledFirst.messages[0]!.id;
      expect(storedId).not.toBe(active.messages[0]!.id);
      const echoed = reduceTaskEvent(
        settledFirst,
        { ...echo, is_replay: false },
        10,
        undefined,
        { base: 9 },
      );
      expect(echoed.messages).toMatchObject([{ id: storedId, correlationId }]);
      expect(echoed.messages[0]?.ackState).toBeUndefined();
    }
  },
);
