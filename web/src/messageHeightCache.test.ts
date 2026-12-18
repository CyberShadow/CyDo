import { expect, it } from "vitest";
import { HeightCache, MAX_ENTRIES } from "./messageHeightCache";

it("returns a measurement only for the estimate it was recorded against", () => {
  const cache = new HeightCache();
  cache.record("row", { height: 160, estimate: 100 });

  expect(cache.get("row", 120)).toBeUndefined();
  expect(cache.get("row", 100)).toBe(160);
});

it("evicts the least recently used entry and refreshes recency on a hit", () => {
  const cache = new HeightCache();
  for (let index = 0; index < MAX_ENTRIES; index++) {
    cache.record(String(index), { height: 160, estimate: 100 });
  }

  expect(cache.get("0", 100)).toBe(160);
  cache.record("new", { height: 180, estimate: 100 });

  expect(cache.size).toBe(MAX_ENTRIES);
  expect(cache.get("1", 100)).toBeUndefined();
  expect(cache.get("0", 100)).toBe(160);
  expect(cache.get("new", 100)).toBe(180);
});
