import { describe, expect, it, vi } from "vitest";
import {
  abbreviateDraft,
  createOrdinaryDraftStore,
} from "./ordinaryDraftStore";

describe("OrdinaryDraftStore", () => {
  it("initializes missing entries from their first hydration value", () => {
    const store = createOrdinaryDraftStore();

    expect(store.ensure("task", "server draft")).toBe("server draft");
    expect(store.ensure("task", "later snapshot")).toBe("server draft");
    expect(store.read("task")).toBe("server draft");
  });

  it("requires an entry before writing or registering", () => {
    const store = createOrdinaryDraftStore();

    expect(() => {
      store.write("missing", "text");
    }).toThrow("Missing ordinary draft: missing");
    expect(() => store.register("missing", () => {})).toThrow(
      "Missing ordinary draft: missing",
    );
  });

  it.each([
    { local: "A", old: "A", setup: "clean", accepted: true },
    { local: "A", old: "B", setup: "clean", accepted: false },
    { local: "", old: "B", setup: "clean", accepted: true },
    { local: "R", old: "S", setup: "recovery", accepted: false },
    { local: "", old: "S", setup: "recovery", accepted: false },
    { local: "R", old: "R", setup: "recovery", accepted: true },
    { local: "A", old: "A", setup: "edit", accepted: true },
  ])(
    "applies remote updates by compare-and-swap for $setup with local '$local' and old '$old'",
    ({ local, old, setup, accepted }) => {
      const store = createOrdinaryDraftStore();
      store.ensure("task", setup === "clean" ? local : "");
      if (setup === "recovery") {
        store.recover("task", [{ seq: 1, text: "R" }]);
        if (local === "") store.write("task", "");
      }
      if (setup === "edit") store.write("task", local);

      expect(
        store.applyRemote("task", { old_draft: old, new_draft: "peer" }),
      ).toBe(accepted);
      expect(store.read("task")).toBe(accepted ? "peer" : local);

      const save = vi.fn(() => true);
      store.saveRecovery("task", save);
      if (setup === "recovery" && !accepted) {
        expect(save).toHaveBeenCalledExactlyOnceWith(local);
      } else {
        expect(save).not.toHaveBeenCalled();
      }
    },
  );

  it("rejects a remote update when local text has diverged", () => {
    const store = createOrdinaryDraftStore();
    const listener = vi.fn();
    store.ensure("task", "local");
    store.register("task", listener);
    listener.mockClear();

    expect(
      store.applyRemote("task", { old_draft: "server", new_draft: "next" }),
    ).toBe(false);
    expect(store.read("task")).toBe("local");
    expect(listener).not.toHaveBeenCalled();
  });

  it("creates a missing remote baseline and applies ordered chains", () => {
    const store = createOrdinaryDraftStore();

    expect(store.applyRemote("task", { old_draft: "A", new_draft: "B" })).toBe(
      true,
    );
    expect(store.applyRemote("task", { old_draft: "B", new_draft: "C" })).toBe(
      true,
    );
    expect(store.applyRemote("task", { old_draft: "C", new_draft: "" })).toBe(
      true,
    );
    expect(store.read("task")).toBe("");
  });

  it("reflects current state immediately and synchronously notifies accepted updates", () => {
    const store = createOrdinaryDraftStore();
    const listener = vi.fn();
    store.ensure("task", "A");

    const unregister = store.register("task", listener);
    expect(listener).toHaveBeenCalledExactlyOnceWith("A");
    listener.mockClear();

    expect(store.applyRemote("task", { old_draft: "A", new_draft: "B" })).toBe(
      true,
    );
    expect(store.read("task")).toBe("B");
    expect(listener).toHaveBeenCalledExactlyOnceWith("B");

    unregister();
  });

  it("rejects duplicate listeners", () => {
    const store = createOrdinaryDraftStore();
    store.ensure("task", "");
    store.register("task", () => {});

    expect(() => store.register("task", () => {})).toThrow(
      "Ordinary draft already has a listener: task",
    );
  });

  it("does not let stale cleanup affect a retired and recreated entry", () => {
    const store = createOrdinaryDraftStore();
    const first = vi.fn();
    const second = vi.fn();
    store.ensure("task", "A");
    const unregisterFirst = store.register("task", first);
    store.retire("task");
    store.ensure("task", "B");
    store.register("task", second);
    second.mockClear();

    unregisterFirst();
    store.write("task", "C");
    store.applyRemote("task", { old_draft: "C", new_draft: "D" });

    expect(second.mock.calls).toEqual([["C"], ["D"]]);
  });

  it("clears all entries", () => {
    const store = createOrdinaryDraftStore();
    store.ensure("first", "A");
    store.ensure("second", "B");

    store.clear();

    expect(store.read("first")).toBeUndefined();
    expect(store.read("second")).toBeUndefined();
  });
});

describe("ordinary draft suggestion origin", () => {
  const typed = { traceId: "first", action: "typed" } as const;
  const fill = { traceId: "second", action: "fill", chipText: "chip" } as const;

  it.each(["", " \t"])("records the first nonblank edit from %j", (initial) => {
    const store = createOrdinaryDraftStore();
    store.ensure("task", initial);
    store.edit("task", "first draft", typed);
    expect(store.readSuggestionOrigin("task")).toEqual(typed);
  });

  it.each([typed, undefined])(
    "keeps the original attribution %j during edits",
    (origin) => {
      const store = createOrdinaryDraftStore();
      store.ensure("task", "");
      store.edit("task", "first draft", origin);
      store.edit("task", "edited draft", fill);
      expect(store.readSuggestionOrigin("task")).toEqual(origin);
    },
  );

  it.each(["", " \t"])("clears the origin when edited to %j", (blank) => {
    const store = createOrdinaryDraftStore();
    store.ensure("task", "");
    store.edit("task", "first draft", typed);
    store.edit("task", blank, fill);
    expect(store.readSuggestionOrigin("task")).toBeUndefined();
  });

  it("clears the origin when an external write replaces the draft", () => {
    const store = createOrdinaryDraftStore();
    store.ensure("task", "");
    store.edit("task", "first draft", typed);
    store.write("task", "replacement");
    expect(store.readSuggestionOrigin("task")).toBeUndefined();
  });

  it("restores the origin after a failed send repopulates the draft", () => {
    const store = createOrdinaryDraftStore();
    store.ensure("task", "unsent draft");
    store.restoreSuggestionOrigin("task", typed);
    expect(store.readSuggestionOrigin("task")).toEqual(typed);
  });

  it("rejects restoring onto a blank draft", () => {
    const store = createOrdinaryDraftStore();
    store.ensure("task", " \t");
    expect(() => {
      store.restoreSuggestionOrigin("task", typed);
    }).toThrow();
  });

  it("rejects replacing an existing origin during restore", () => {
    const store = createOrdinaryDraftStore();
    store.ensure("task", "");
    store.edit("task", "draft", typed);
    expect(() => {
      store.restoreSuggestionOrigin("task", fill);
    }).toThrow();
    expect(store.readSuggestionOrigin("task")).toEqual(typed);
  });
});

describe("ordinary draft presence", () => {
  function observe() {
    const notify = vi.fn();
    const store = createOrdinaryDraftStore(notify);
    return { store, notify };
  }

  it("establishes local presence when an entry is first seeded", () => {
    const { store, notify } = observe();
    store.ensure("saved", "draft");
    store.ensure("saved", "different seed");
    store.ensure("blank", " \t");

    expect(notify.mock.calls).toEqual([
      ["saved", true],
      ["blank", false],
    ]);
  });

  it("notifies only when a local write changes blankness", () => {
    const { store, notify } = observe();
    store.ensure("task", "");
    notify.mockClear();
    store.write("task", "a");
    expect(notify).toHaveBeenCalledTimes(1);

    store.write("task", "ab");
    expect(notify).toHaveBeenCalledTimes(1);

    store.write("task", "  \n");
    expect(notify).toHaveBeenCalledTimes(2);

    store.write("task", "");
    expect(notify).toHaveBeenCalledTimes(2);
  });

  it("notifies when the first recovery fills a blank entry", () => {
    const { store, notify } = observe();
    store.ensure("task", "");
    notify.mockClear();

    store.recover("task", [{ seq: 1, text: "first" }]);
    expect(notify).toHaveBeenCalledTimes(1);
    store.recover("task", [{ seq: 2, text: "second" }]);
    expect(store.read("task")).toBe("second\n\nfirst");
    expect(notify).toHaveBeenCalledTimes(1);
  });

  it("leaves remote presence publication to the receipt handler", () => {
    const { store, notify } = observe();

    expect(store.applyRemote("task", { old_draft: "", new_draft: "x" })).toBe(
      true,
    );
    expect(store.presence("task")).toBe(true);
    expect(store.applyRemote("task", { old_draft: "x", new_draft: "y" })).toBe(
      true,
    );
    expect(store.applyRemote("task", { old_draft: "x", new_draft: "" })).toBe(
      false,
    );
    expect(store.presence("task")).toBe(true);
    expect(store.applyRemote("task", { old_draft: "y", new_draft: "" })).toBe(
      true,
    );
    expect(store.presence("task")).toBe(false);
    expect(notify).not.toHaveBeenCalled();
  });

  it("notifies when entries are removed", () => {
    const { store, notify } = observe();
    store.ensure("first", "draft");
    store.ensure("second", "");
    store.ensure("third", "another draft");
    notify.mockClear();
    store.retire("missing");
    expect(notify).not.toHaveBeenCalled();

    store.retire("first");
    expect(notify).toHaveBeenCalledTimes(1);
    store.clear();
    expect(notify).toHaveBeenCalledTimes(3);
    store.clear();
    expect(notify).toHaveBeenCalledTimes(3);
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
