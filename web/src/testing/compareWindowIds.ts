import { expect } from "vitest";
import {
  append,
  replay,
  type HistoryOperation,
} from "../historyWindowTestHelpers";
import type { DisplayMessage, TaskState } from "../types";

type ExpectedDifference = readonly [
  cut: number,
  target: "live" | number,
  rowSeq: number,
  windowId: string,
  widerId: string,
];

const receiptBeforeCut = (widerId: string): ExpectedDifference[] => [
  [2, "live", 2, "user-echo-0-2", widerId],
  [2, 0, 2, "user-echo-0-2", widerId],
];

// The wider replay inherits the ID of a receipt or pending start created
// before the cut. None of these user rows has block IDs.
export const userReferenceIdentityDifferences: Readonly<
  Record<string, readonly ExpectedDifference[] | undefined>
> = {
  "Claude receipt, replay echo and steering": receiptBeforeCut("user-nonce-M"),
  "Claude receipt, harness acknowledgement and replay echo": [
    [3, "live", 3, "user-echo-0-3", "user-nonce-n"],
    [3, 0, 3, "user-echo-0-3", "user-nonce-n"],
  ],
  "Agent-acknowledged receipt": receiptBeforeCut("user-nonce-n"),
  "An echo clears the receipt’s expected native identity":
    receiptBeforeCut("user-nonce-B"),
};

export const generatedIdentityDifferences: readonly ExpectedDifference[] = [
  [3, "live", 3, "user-echo-0-3", "user-echo-0-2"],
  [3, 0, 3, "user-echo-0-3", "user-echo-0-2"],
  [3, 2, 3, "user-echo-0-3", "user-echo-0-2"],
];

function first(row: DisplayMessage): number | undefined {
  return Array.isArray(row.seq) ? row.seq[0] : row.seq;
}

export function expectUniqueMessageIds(state: TaskState, label: string) {
  const ids = state.messages.map((row) => row.id);
  expect(new Set(ids).size, label).toBe(ids.length);
}

export function compareWindowIds(
  name: string,
  initial: TaskState,
  operations: HistoryOperation[],
  cuts: number[],
  expected: readonly ExpectedDifference[] = [],
) {
  const starts = [...new Set([0, ...cuts])].sort((a, b) => a - b);
  const windows = starts.map((start) => replay(initial, operations, start));
  let live = initial;
  for (const op of operations) {
    live = append(live, [op]);
    expectUniqueMessageIds(live, `${name}, live seq ${op.seq}`);
  }
  for (const [index, start] of starts.entries()) {
    expectUniqueMessageIds(windows[index]!, `${name}, replay from ${start}`);
  }
  let checked = 0;
  const differences = [];
  for (const [index, start] of starts.entries()) {
    for (const row of windows[index]!.messages) {
      const seq = first(row);
      if (row.parentToolUseId || seq === undefined || seq < start) continue;
      for (const [label, target] of [
        ["live", live] as const,
        ...windows.slice(0, index).map((w, i) => [starts[i]!, w] as const),
      ]) {
        const match = target.messages.find(
          (candidate) =>
            !candidate.parentToolUseId &&
            (Array.isArray(candidate.seq)
              ? candidate.seq.includes(seq)
              : candidate.seq === seq),
        );
        if (
          match?.id !== row.id ||
          JSON.stringify(match.blockIds) !== JSON.stringify(row.blockIds)
        ) {
          differences.push({
            cut: start,
            target: label,
            rowSeq: seq,
            windowId: row.id,
            widerId: match?.id,
            windowBlocks: row.blockIds,
            widerBlocks: match?.blockIds,
          });
        } else {
          checked++;
        }
      }
    }
  }
  expect(differences, name).toStrictEqual(
    expected.map(([cut, target, rowSeq, windowId, widerId]) => ({
      cut,
      target,
      rowSeq,
      windowId,
      widerId,
      windowBlocks: undefined,
      widerBlocks: undefined,
    })),
  );
  console.log("ID MATRIX", JSON.stringify({ name, checked, differences }));
}
