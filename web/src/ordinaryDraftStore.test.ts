import { describe, expect, it, vi } from "vitest";
import {
  abbreviateDraft,
  collectInputDraftTids,
  createOrdinaryDraftStore,
} from "./ordinaryDraftStore";
import { makeTaskState } from "./types";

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

describe("ordinary draft presence", () => {
  function observe() {
    const store = createOrdinaryDraftStore();
    const notify = vi.fn();
    store.observePresence(notify);
    return { store, notify };
  }

  it("notifies only when a local write changes blankness", () => {
    const { store, notify } = observe();
    store.ensure("task", "");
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

    store.recover("task", [{ seq: 1, text: "first" }]);
    expect(notify).toHaveBeenCalledTimes(1);
    store.recover("task", [{ seq: 2, text: "second" }]);
    expect(store.read("task")).toBe("second\n\nfirst");
    expect(notify).toHaveBeenCalledTimes(1);
  });

  it("notifies for accepted remote updates that change blankness", () => {
    const { store, notify } = observe();

    store.applyRemote("task", { old_draft: "", new_draft: "x" });
    expect(notify).toHaveBeenCalledTimes(1);
    store.applyRemote("task", { old_draft: "x", new_draft: "y" });
    expect(notify).toHaveBeenCalledTimes(1);
    store.applyRemote("task", { old_draft: "x", new_draft: "" });
    expect(notify).toHaveBeenCalledTimes(1);
    store.applyRemote("task", { old_draft: "y", new_draft: "" });
    expect(notify).toHaveBeenCalledTimes(2);
  });

  it("notifies when entries are removed", () => {
    const { store, notify } = observe();
    store.ensure("first", "draft");
    store.ensure("second", "");
    store.ensure("third", "another draft");
    store.retire("missing");
    expect(notify).not.toHaveBeenCalled();

    store.retire("first");
    expect(notify).toHaveBeenCalledTimes(1);
    store.clear();
    expect(notify).toHaveBeenCalledTimes(2);
    store.clear();
    expect(notify).toHaveBeenCalledTimes(2);
  });

  it("rejects a second observer", () => {
    const { store } = observe();
    expect(() => {
      store.observePresence(vi.fn());
    }).toThrow();
  });
});

describe("collectInputDraftTids", () => {
  it("uses the local text when present and falls back to the server draft", () => {
    const tasks = [
      { ...makeTaskState(1), status: "completed", serverDraft: "stale" },
      { ...makeTaskState(2), status: "completed" },
      { ...makeTaskState(3), status: "completed", serverDraft: "saved" },
      { ...makeTaskState(4), status: "completed", serverDraft: " \t\n" },
    ] as const;
    const store = createOrdinaryDraftStore();
    store.ensure(tasks[0].uuid, "");
    store.ensure(tasks[1].uuid, "local");

    expect(collectInputDraftTids(tasks, store)).toEqual(new Set([2, 3]));
  });

  it("excludes unstarted pending tasks and tasks without a tid", () => {
    const pending = { ...makeTaskState(1), serverDraft: "draft" };
    const started = {
      ...makeTaskState(2),
      serverDraft: "follow-up",
      messages: [
        {
          id: "initial",
          type: "user" as const,
          content: [{ type: "text" as const, text: "initial prompt" }],
        },
      ],
    };
    const unidentified = {
      ...makeTaskState(null),
      status: "completed" as const,
      serverDraft: "draft",
    };

    expect(
      collectInputDraftTids(
        [pending, started, unidentified],
        createOrdinaryDraftStore(),
      ),
    ).toEqual(new Set([2]));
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
