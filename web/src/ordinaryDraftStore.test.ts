import { describe, expect, it, vi } from "vitest";
import {
  abbreviateDraft,
  createOrdinaryDraftStore,
} from "./ordinaryDraftStore";

function adapter() {
  const text = new Map<string, string>();
  const onEdit = vi.fn((uuid: string, value: string) => {
    text.set(uuid, value);
  });
  const store = createOrdinaryDraftStore((uuid) => text.get(uuid), onEdit);
  return { store, text, onEdit };
}

describe("OrdinaryDraftStore", () => {
  it("forwards edits to the model", () => {
    const { store, onEdit } = adapter();
    store.edit("task", "typed draft");
    expect(onEdit).toHaveBeenCalledExactlyOnceWith("task", "typed draft");
  });

  it("reflects current text immediately and publishes a prepend synchronously", () => {
    const { store, text } = adapter();
    const listener = vi.fn();
    text.set("task", "draft");
    const unregister = store.register("task", listener);
    expect(listener).toHaveBeenCalledExactlyOnceWith("draft");
    listener.mockClear();

    text.set("task", "recalled\n\ndraft");
    store.publish("task", true, false);
    expect(listener).toHaveBeenCalledExactlyOnceWith("recalled\n\ndraft", true);
    unregister();
    store.publish("task", false, false);
    expect(listener).toHaveBeenCalledTimes(1);
  });

  it("accepts a subscriber before model hydration", () => {
    const { store, text } = adapter();
    const listener = vi.fn();
    store.register("task", listener);
    expect(listener).not.toHaveBeenCalled();

    text.set("task", "first snapshot");
    store.publish("task", false, false);
    expect(listener).toHaveBeenCalledExactlyOnceWith("first snapshot", false);
  });

  it("rejects duplicate listeners", () => {
    const { store } = adapter();
    store.register("task", () => {});
    expect(() => store.register("task", () => {})).toThrow(
      "Ordinary draft already has a listener: task",
    );
  });

  it("keeps a replacement subscription when stale cleanup runs", () => {
    const { store, text } = adapter();
    const unregister = store.register("task", vi.fn());
    store.retire("task");
    const listener = vi.fn();
    store.register("task", listener);

    unregister();
    text.set("task", "new draft");
    store.publish("task", false, false);
    expect(listener).toHaveBeenCalledExactlyOnceWith("new draft", false);
  });

  it("retires every subscriber and clears suggestion origins on reset", () => {
    const { store } = adapter();
    const retireFirst = vi.fn();
    const retireSecond = vi.fn();
    store.register("first", vi.fn(), retireFirst);
    store.register("second", vi.fn(), retireSecond);
    store.edit("first", "draft", { traceId: "trace", action: "typed" });

    store.clear();
    store.clear();
    expect(retireFirst).toHaveBeenCalledTimes(1);
    expect(retireSecond).toHaveBeenCalledTimes(1);
    expect(store.readSuggestionOrigin("first")).toBeUndefined();
  });
});

describe("ordinary draft suggestion origin", () => {
  const typed = { traceId: "first", action: "typed" } as const;
  const fill = { traceId: "second", action: "fill", chipText: "chip" } as const;

  it.each(["", " \t"])("records the first nonblank edit from %j", (initial) => {
    const { store, text } = adapter();
    text.set("task", initial);
    store.edit("task", "first draft", typed);
    expect(store.readSuggestionOrigin("task")).toEqual(typed);
  });

  it.each([typed, undefined])(
    "keeps the original attribution %j during edits",
    (origin) => {
      const { store, text } = adapter();
      text.set("task", "");
      store.edit("task", "first draft", origin);
      store.edit("task", "edited draft", fill);
      expect(store.readSuggestionOrigin("task")).toEqual(origin);
    },
  );

  it.each(["", " \t"])("clears the origin when edited to %j", (blank) => {
    const { store, text } = adapter();
    text.set("task", "");
    store.edit("task", "first draft", typed);
    store.edit("task", blank, fill);
    expect(store.readSuggestionOrigin("task")).toBeUndefined();
  });

  it("clears the origin when an external write replaces the draft", () => {
    const { store, text } = adapter();
    text.set("task", "");
    store.edit("task", "first draft", typed);
    text.set("task", "replacement");
    store.publish("task", false, false);
    expect(store.readSuggestionOrigin("task")).toBeUndefined();
  });
  it("preserves the origin when publishing an ordinary edit", () => {
    const { store } = adapter();
    store.edit("task", "first draft", typed);
    store.publish("task", false, true);
    expect(store.readSuggestionOrigin("task")).toEqual(typed);
  });
});

describe("abbreviateDraft", () => {
  it("trims a short draft and preserves its line breaks", () => {
    expect(abbreviateDraft("  first\nsecond  ")).toBe("first\nsecond");
  });

  it("keeps a whole emoji at the 300-character boundary", () => {
    const limit = "x".repeat(299) + "😀";
    expect(abbreviateDraft(limit)).toBe(limit);
    expect(abbreviateDraft(limit + "y")).toBe(limit + "…");
  });

  it("cuts text after 300 characters", () => {
    const limit = "x".repeat(300);
    expect(abbreviateDraft(limit)).toBe(limit);
    expect(abbreviateDraft(limit + "y")).toBe(limit + "…");
  });

  it("cuts text after eight lines", () => {
    const limit = Array.from({ length: 8 }, (_, i) => `line ${i + 1}`).join(
      "\n",
    );
    expect(abbreviateDraft(limit)).toBe(limit);
    expect(abbreviateDraft(limit + "\nline 9")).toBe(limit + "…");
    expect(abbreviateDraft(limit + "😀\nline 9")).toBe(limit + "😀…");
  });
});
