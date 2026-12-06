import { expect } from "vitest";
import type { Mock } from "vitest";
import type { Connection } from "../connection";

type Calls<T extends (...args: never[]) => unknown> = Pick<Mock<T>, "mock">;

export function expectSendWireOrder(
  connection: {
    requestHistory: Calls<Connection["requestHistory"]>;
    sendMessage: Calls<Connection["sendMessage"]>;
  },
  outboxOrder: ReadonlyMap<number, readonly string[]>,
  invalidations: readonly { tid: number; order: number }[] = [],
): void {
  const { requestHistory, sendMessage } = connection;
  const lastWritten = new Map<number, number>();
  const nonces = new Set<string>();
  for (const [index, [tid, , nonce]] of sendMessage.mock.calls.entries()) {
    if (sendMessage.mock.results[index]?.value !== true) continue;
    const write = sendMessage.mock.invocationCallOrder[index]!;
    const lastInvalidation = Math.max(
      0,
      ...invalidations
        .filter((entry) => entry.tid === tid && entry.order < write)
        .map((entry) => entry.order),
    );
    expect(
      requestHistory.mock.calls.some(([requestedTid], requestIndex) => {
        const request = requestHistory.mock.invocationCallOrder[requestIndex]!;
        return (
          requestedTid === tid &&
          requestHistory.mock.results[requestIndex]?.value === true &&
          lastInvalidation < request &&
          request < write
        );
      }),
      `history request before writing ${nonce}`,
    ).toBe(true);
    expect(nonces.has(nonce), `duplicate write of ${nonce}`).toBe(false);
    nonces.add(nonce);
    const position = outboxOrder.get(tid)?.indexOf(nonce) ?? -1;
    expect(position, `outbox position of ${nonce}`).toBeGreaterThan(
      lastWritten.get(tid) ?? -1,
    );
    lastWritten.set(tid, position);
  }
}
