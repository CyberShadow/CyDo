import { expect, it } from "vitest";
import { reduceTaskEvent, reduceUnconfirmedUserMessage } from "./taskFrames";
import type { ItemStartedEvent } from "./protocol";
import { makeTaskState } from "./types";

it("reconciles a Codex native echo with its stored receipt by clientId", () => {
  const browserNonce = "browser-domain";
  const correlationId = "d0950749-810e-4d37-bc7c-80b26653d79b";
  const active = { ...makeTaskState(1), driver: "codex" };
  const echo: ItemStartedEvent = {
    type: "item/started",
    item_type: "user_message",
    item_id: "native-id",
    correlation_id: correlationId,
    content: [{ type: "text", text: "same text" }],
  };
  const received = reduceUnconfirmedUserMessage(
    active,
    { ...echo, item_id: "receipt" },
    browserNonce,
    undefined,
    true,
    9,
    correlationId,
    null,
  );
  expect(received.messages).toMatchObject([
    { correlationId, seq: 9, originSeq: 9 },
  ]);
  const storedId = received.messages[0]!.id;
  const echoed = reduceTaskEvent(received, echo, 10, undefined, { base: 9 });
  expect(echoed.messages).toMatchObject([
    { id: storedId, correlationId, rawSource: echo },
  ]);
  expect(echoed.messages[0]?.ackState).toBeUndefined();
});
