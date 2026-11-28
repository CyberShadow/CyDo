import { describe, expect, it } from "vitest";
import {
  dirty,
  fieldSync,
  observeField,
  rebaseField,
  sendField,
  settleField,
} from "./fieldSync";

describe("field sync", () => {
  it("settles writes in order and retains only the final refusal", () => {
    const pending = sendField(
      sendField(fieldSync("A"), "one", "B"),
      "two",
      "C",
    );
    expect(() => settleField(pending, "two")).toThrow("Out-of-order");
    const earlier = settleField(pending, "one", "earlier refusal");
    expect(earlier.superseded).toBe(true);
    expect(earlier.sync.rejected).toBeNull();
    expect(settleField(earlier.sync, "two", "refused").sync).toEqual({
      base: "C",
      pending: [],
      rejected: "refused",
    });
  });

  it.each([true, false])(
    "ignores observations while pending with frozen=%s",
    (frozen) => {
      const pending = sendField(fieldSync("A"), "one", "B");
      expect(observeField(pending, "B", "peer", "A", frozen)).toEqual([
        pending,
        "B",
      ]);
      expect(() => rebaseField(pending, "peer")).toThrow("pending writes");
    },
  );

  it.each(["clean", "dirty", "rejected"])(
    "ignores repeated snapshots for a %s field",
    (kind) => {
      const sync =
        kind === "rejected"
          ? settleField(sendField(fieldSync("A"), "one", "B"), "one", "refused")
              .sync
          : fieldSync("A");
      const desired = kind === "clean" ? "A" : "B";
      expect(observeField(sync, desired, "A", "A", false)).toEqual([
        sync,
        desired,
      ]);
    },
  );

  it("adopts an observation for a clean field and clears its error", () => {
    const rejected = settleField(
      sendField(fieldSync("A"), "one", "B"),
      "one",
      "refused",
    ).sync;
    expect(observeField(rejected, "B", "peer", "A", false)).toEqual([
      fieldSync("peer"),
      "peer",
    ]);
    expect(rebaseField(rejected, "peer")).toEqual(fieldSync("peer"));
  });

  it.each([
    ["B", false],
    ["A", true],
  ] as const)(
    "advances the base while retaining desired=%s with frozen=%s",
    (desired, frozen) => {
      const [sync, value] = observeField(
        fieldSync("A"),
        desired,
        "peer",
        "A",
        frozen,
      );
      expect(sync).toEqual(fieldSync("peer"));
      expect(value).toBe(desired);
      expect(dirty(sync, value)).toBe(true);
    },
  );
});
