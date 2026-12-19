import { expect, it } from "vitest";
import {
  recordStoredSubmission,
  type StoredSubmissions,
} from "./storedSubmissions";

it("preserves nonce membership across snapshots, including prefixes and UTF-16 boundaries", () => {
  const keys = ["send", "send-more", "send\0", "\uffff", "\u{1f600}", "sen"];
  let root: StoredSubmissions | undefined;
  const snapshots = keys.map((key) => {
    root = recordStoredSubmission(root, key, "receipt");
    return root;
  });

  for (const [index, snapshot] of snapshots.entries()) {
    expect(
      keys.filter(
        (key) => recordStoredSubmission(snapshot, key, "echo") === snapshot,
      ),
    ).toEqual(keys.slice(0, index + 1));
  }
  expect(() => recordStoredSubmission(root, "send", "receipt")).toThrow(
    /duplicate user receipt/i,
  );
});

it("finds all 20,000 successively longer prefixes", () => {
  const count = 20_000;
  const full = "x".repeat(count);
  let root: StoredSubmissions | undefined;
  for (let length = 1; length <= count; length++) {
    root = recordStoredSubmission(root, full.slice(0, length), "receipt");
  }
  const missing: number[] = [];
  for (let length = 1; length <= count; length++) {
    if (recordStoredSubmission(root, full.slice(0, length), "echo") !== root)
      missing.push(length);
  }
  expect(missing).toEqual([]);
});

it("upgrades an echo leaf once and shares the receipt root with later echoes", () => {
  const first = recordStoredSubmission(undefined, "send-a", "echo");
  const echoes = recordStoredSubmission(first, "send-b", "echo");
  const received = recordStoredSubmission(echoes, "send-b", "receipt");
  expect(recordStoredSubmission(received, "send-a", "echo")).toBe(received);
  expect(recordStoredSubmission(received, "send-b", "echo")).toBe(received);
  expect(() => recordStoredSubmission(received, "send-b", "receipt")).toThrow(
    "Duplicate user receipt for browser nonce send-b",
  );
  expect(recordStoredSubmission(received, "send-b", "echo")).toBe(received);
  expect(() =>
    recordStoredSubmission(echoes, "send-b", "receipt"),
  ).not.toThrow();
});
