import { expect, it } from "vitest";
import { makeTaskState } from "./types";

it("allocates 100,000 distinct task keys without relying on task IDs", () => {
  const keys = new Set<string>();
  for (let i = 0; i < 100_000; i++) {
    keys.add(makeTaskState(1).uuid);
  }
  expect(keys.size).toBe(100_000);
  expect([...keys].every((key) => /^t:\d+$/.test(key))).toBe(true);
});
