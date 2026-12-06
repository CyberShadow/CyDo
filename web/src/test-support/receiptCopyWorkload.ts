import { vi } from "vitest";
import type { AgnosticEvent } from "../protocol";
import { WriteBatch } from "../writeBatch";

// Keep the transcript empty between receipts to isolate nonce tracking.
export function receiptAndCancellation(tid: number, index: number) {
  const nonce = `send-${index}`;
  const seq = 2 * index;
  return [
    {
      tid,
      seq,
      unconfirmedUserEvent: {
        type: "item/started",
        item_type: "user_message",
        item_id: nonce,
        pending: true,
      } satisfies AgnosticEvent,
      browser_nonce: nonce,
      correlation_id: nonce,
      base: null,
    },
    {
      tid,
      seq: seq + 1,
      ts: seq + 1,
      event: {
        type: "user_message/consumed",
        uuid: nonce,
        correlation_id: nonce,
        consumed_as: "cancelled",
      } satisfies AgnosticEvent,
      base: seq,
    },
  ] as const;
}

export function measureBatchCopies(run: () => void): number {
  let copies = 0;
  // The spy delegates with the receiver from the original call.
  // eslint-disable-next-line @typescript-eslint/unbound-method
  const close = WriteBatch.prototype.close;
  const spy = vi
    .spyOn(WriteBatch.prototype, "close")
    .mockImplementation(function (this: WriteBatch) {
      copies += this.copiedEntries;
      close.call(this);
    });
  try {
    run();
    return copies;
  } finally {
    spy.mockRestore();
  }
}
