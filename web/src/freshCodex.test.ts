import { reduceFixtureTaskEvent as reduceTaskEvent } from "./testing/isolatedEventFixtures";
import { beginTaskHistoryReplay } from "./historyReplayReset";
import { expect, it } from "vitest";
import { applyTaskControl, reduceUnconfirmedUserMessage } from "./taskFrames";
import type { ItemStartedEvent } from "./protocol";
import { makeTaskState } from "./types";

it.each(["receipt", "duplicate"] as const)(
  "reconciles a Codex clientId after explicit browser settlement by %s",
  (disposition) => {
    const browserNonce = "browser-domain";
    const correlationId = "d0950749-810e-4d37-bc7c-80b26653d79b";
    const content = [{ type: "text" as const, text: "same text" }];
    const active = {
      ...makeTaskState(1),
      driver: "codex",
      historyLoaded: true,
      historyWindowStart: 4,
      messages: [
        {
          id: "local",
          type: "user" as const,
          nonce: browserNonce,
          ackState: 4 as const,
          pending: true,
          isProvisional: true,
          content,
        },
      ],
    };
    const reset = applyTaskControl(active, {
      type: "task_reload",
      tid: 1,
      reason: "exit",
    });
    const start = beginTaskHistoryReplay(reset, {
      type: "task_history_start",
      tid: 1,
      total: 1,
      window_start: 9,
      history_length: 10,
      user_before_window: true,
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
      ...reduceTaskEvent(start, event, 9),
      historyLoaded: true,
    });
    const settle = (task: ReturnType<typeof makeTaskState>) =>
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
            9,
            correlationId,
          );

    expect(
      settle(replay({ ...echo, correlation_id: "different" })).messages,
    ).toHaveLength(2);
    expect(
      settle(replay({ ...echo, correlation_id: browserNonce })).messages,
    ).toHaveLength(2);
    const unmatched = replay(echo);
    expect(unmatched.messages[0]).toMatchObject({ id: "local", ackState: 4 });
    const matched = settle(unmatched);
    expect(matched.messages).toMatchObject([
      { correlationId, rawSource: echo },
    ]);
    expect(matched.messages[0]?.ackState).toBeUndefined();
    expect(matched.recoveredDrafts).toEqual([]);

    const settledFirst = settle(active);
    expect(settledFirst.messages).toMatchObject([
      { id: "local", correlationId },
    ]);
    const echoed = reduceTaskEvent(
      settledFirst,
      { ...echo, is_replay: false },
      9,
    );
    expect(echoed.messages).toMatchObject([{ id: "local", correlationId }]);
    expect(echoed.messages[0]?.ackState).toBeUndefined();
  },
);
