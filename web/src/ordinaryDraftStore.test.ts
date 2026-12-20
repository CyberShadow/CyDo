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
    store.publish("task", true);
    expect(listener).toHaveBeenCalledExactlyOnceWith("recalled\n\ndraft", true);
    unregister();
    store.publish("task", false);
    expect(listener).toHaveBeenCalledTimes(1);
  });

  it("accepts a subscriber before model hydration", () => {
    const { store, text } = adapter();
    const listener = vi.fn();
    store.register("task", listener);
    expect(listener).not.toHaveBeenCalled();

    text.set("task", "first snapshot");
    store.publish("task", false);
    expect(listener).toHaveBeenCalledExactlyOnceWith("first snapshot", false);
  });

  it("publishes the draft to both listeners for one task", () => {
    const { store, text } = adapter();
    const first = vi.fn();
    const second = vi.fn();
    store.register("task", first);
    store.register("task", second);

    text.set("task", "shared draft");
    store.publish("task", false);

    expect(first).toHaveBeenCalledExactlyOnceWith("shared draft", false);
    expect(second).toHaveBeenCalledExactlyOnceWith("shared draft", false);
  });

  it("retires both listeners for one task", () => {
    const { store, text } = adapter();
    const first = vi.fn();
    const second = vi.fn();
    const retireFirst = vi.fn();
    const retireSecond = vi.fn();
    store.register("task", first, retireFirst);
    store.register("task", second, retireSecond);

    store.retire("task");
    text.set("task", "replacement draft");
    store.publish("task", false);

    expect(retireFirst).toHaveBeenCalledTimes(1);
    expect(retireSecond).toHaveBeenCalledTimes(1);
    expect(first).not.toHaveBeenCalled();
    expect(second).not.toHaveBeenCalled();
  });

  it("unregisters only the listener that was removed", () => {
    const { store, text } = adapter();
    const first = vi.fn();
    const second = vi.fn();
    const unregister = store.register("task", first);
    store.register("task", second);

    unregister();
    text.set("task", "remaining draft");
    store.publish("task", false);

    expect(first).not.toHaveBeenCalled();
    expect(second).toHaveBeenCalledExactlyOnceWith("remaining draft", false);
  });

  it("keeps a replacement subscription when stale cleanup runs", () => {
    const { store, text } = adapter();
    const unregister = store.register("task", vi.fn());
    store.retire("task");
    const listener = vi.fn();
    store.register("task", listener);

    unregister();
    text.set("task", "new draft");
    store.publish("task", false);
    expect(listener).toHaveBeenCalledExactlyOnceWith("new draft", false);
  });

  it("retires every subscriber on reset", () => {
    const { store } = adapter();
    const retireFirst = vi.fn();
    const retireSecond = vi.fn();
    store.register("first", vi.fn(), retireFirst);
    store.register("second", vi.fn(), retireSecond);
    store.edit("first", "draft");

    store.clear();
    store.clear();
    expect(retireFirst).toHaveBeenCalledTimes(1);
    expect(retireSecond).toHaveBeenCalledTimes(1);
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
