import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { isPendingSend, outbox } from "./outbox";

const entries = new Map<string, string>();
const getItem = vi.fn((key: string) => entries.get(key) ?? null);
const setItem = vi.fn((key: string, value: string) => entries.set(key, value));

Object.defineProperty(globalThis, "localStorage", {
  value: {
    getItem,
    setItem,
  },
});

describe("outbox task reload", () => {
  beforeEach(() => {
    entries.clear();
    setItem.mockClear();
  });

  afterEach(() => {
    outbox.removeForTask(1);
  });

  const ledgerKey = "cydo.outbox.accepted-draft-images.v1";
  const storageKey = "cydo.outbox.v1";
  const imageSend = {
    tid: 1,
    nonce: "image-send",
    content: [{ type: "draft_image", id: "image-1" }],
    createdAt: 1,
  };

  it("stops hiding and replaying a send after a peer cancels it", async () => {
    vi.resetModules();
    const { outbox: peer } = await import("./outbox");
    outbox.add(imageSend);

    const cancelled = { ...imageSend, cancelledWithAttachments: true } as const;
    peer.add(cancelled);

    expect(peer.byTid(1)).toEqual([cancelled]);
    expect.soft(outbox.byTid(1).filter(isPendingSend)).toEqual([]);
    expect(outbox.hiddenDraftImageIds(1)).toEqual(new Set());
  });

  it("sees a peer's acceptance and keeps the accepted image hidden", async () => {
    vi.resetModules();
    const { outbox: peer } = await import("./outbox");
    outbox.add(imageSend);

    peer.acceptSend(1, imageSend.nonce);

    expect(peer.byTid(1)).toEqual([]);
    expect(outbox.hiddenDraftImageIds(1)).toEqual(new Set(["image-1"]));
    expect(outbox.byTid(1)).toEqual([]);
  });

  it("keeps an image hidden when a peer accepts between storage reads", () => {
    entries.set(storageKey, JSON.stringify([imageSend]));
    getItem.mockImplementationOnce((key) => {
      const beforeSettlement = entries.get(key) ?? null;
      entries.set(ledgerKey, JSON.stringify({ 1: ["image-1"] }));
      entries.set(storageKey, "[]");
      return beforeSettlement;
    });

    expect(outbox.hiddenDraftImageIds(1)).toEqual(new Set(["image-1"]));
  });

  it("keeps an accepted image hidden by writing the ledger before removing its send", () => {
    outbox.add(imageSend);
    setItem.mockClear();

    const listener = vi.fn(() => ({
      pending: outbox.byTid(1),
      hidden: [...outbox.hiddenDraftImageIds(1)],
    }));
    const unsubscribe = outbox.subscribe(listener);
    try {
      outbox.acceptSend(1, imageSend.nonce);
      outbox.acceptSend(1, imageSend.nonce);

      expect(setItem.mock.calls).toEqual([
        [ledgerKey, JSON.stringify({ 1: ["image-1"] })],
        [storageKey, "[]"],
      ]);
      expect(listener).toHaveBeenCalledOnce();
      expect(listener).toHaveReturnedWith({ pending: [], hidden: ["image-1"] });
      expect(outbox.hiddenDraftImageIds(2)).toEqual(new Set());
    } finally {
      unsubscribe();
    }
  });

  it("keeps a send pending when the acceptance ledger write fails and settles it on retry", () => {
    outbox.add(imageSend);
    setItem.mockClear();
    setItem.mockImplementationOnce(() => {
      throw new DOMException("ledger quota", "QuotaExceededError");
    });

    outbox.acceptSend(1, imageSend.nonce);

    expect(setItem.mock.calls.map(([key]) => key)).toEqual([ledgerKey]);
    expect(JSON.parse(entries.get(storageKey)!)).toEqual([imageSend]);
    expect(entries.has(ledgerKey)).toBe(false);
    expect.soft(outbox.byTid(1)).toEqual([imageSend]);
    expect(outbox.hiddenDraftImageIds(1)).toEqual(new Set(["image-1"]));

    outbox.acceptSend(1, imageSend.nonce);

    expect(outbox.byTid(1)).toEqual([]);
    expect.soft(JSON.parse(entries.get(storageKey)!)).toEqual([]);
    expect(entries.get(ledgerKey)).toBe(JSON.stringify({ 1: ["image-1"] }));
  });

  it("excludes rejected images from the acceptance ledger", () => {
    outbox.add(imageSend);
    const recovery = { ...imageSend, content: [], recoveredDraft: "try again" };
    outbox.add(recovery);
    outbox.acceptSend(1, imageSend.nonce);

    expect(outbox.byTid(1)).toEqual([recovery]);
    expect(outbox.hiddenDraftImageIds(1)).toEqual(new Set());
  });

  it("reads pending image references from the legacy array record", () => {
    entries.set(storageKey, JSON.stringify([imageSend]));

    expect(outbox.byTid(1)).toEqual([imageSend]);
    expect(outbox.hasTask(1)).toBe(true);
    expect(outbox.hasTask(41)).toBe(false);
    expect(outbox.hiddenDraftImageIds(1)).toEqual(new Set(["image-1"]));
    expect(setItem).not.toHaveBeenCalled();

    outbox.acceptSend(1, imageSend.nonce);
    expect(JSON.parse(entries.get(storageKey)!)).toEqual([]);
    expect(JSON.parse(entries.get(ledgerKey)!)).toEqual({ 1: ["image-1"] });
    expect(outbox.hasTask(1)).toBe(true);
    outbox.removeForTask(1);
    expect(outbox.hasTask(1)).toBe(false);
  });

  it("writes the legacy array for an explicit removal even when there is no entry", () => {
    outbox.remove("missing");
    outbox.removeForTask(41);

    expect(setItem.mock.calls).toEqual([
      [storageKey, "[]"],
      [storageKey, "[]"],
    ]);
  });

  it("only settles a matching task and entry kind without writing on misses", () => {
    const send = { tid: 1, nonce: "send", content: [], createdAt: 1 };
    const draft = { ...send, nonce: "draft", recoveredDraft: "" };
    outbox.add(send);
    outbox.add(draft);
    setItem.mockClear();

    const listener = vi.fn();
    const unsubscribe = outbox.subscribe(listener);
    try {
      outbox.acceptSend(2, "send");
      outbox.acceptSend(1, "draft");
      outbox.acceptSend(1, "historical-echo");
      outbox.acknowledgeDraft(2, "draft");
      outbox.acknowledgeDraft(1, "send");
      expect(outbox.all()).toEqual([send, draft]);
      expect(setItem).not.toHaveBeenCalled();
      expect(listener).not.toHaveBeenCalled();

      outbox.acceptSend(1, "send");
      expect(outbox.all()).toEqual([draft]);
      outbox.acknowledgeDraft(1, "draft");
      expect(outbox.all()).toEqual([]);
      expect(setItem).toHaveBeenCalledTimes(2);
      expect(listener).toHaveBeenCalledTimes(2);
    } finally {
      unsubscribe();
    }
  });

  it("clears submitted entries for the reloaded task without affecting another task", () => {
    outbox.add({
      tid: 1,
      nonce: "submitted",
      content: "removed",
      createdAt: 1,
    });
    outbox.add({ tid: 2, nonce: "other", content: "draft", createdAt: 2 });

    outbox.removeForTask(1);

    expect(outbox.byTid(1)).toEqual([]);
    expect(outbox.byTid(2)).toEqual([
      { tid: 2, nonce: "other", content: "draft", createdAt: 2 },
    ]);
  });

  it("replaces the rejected entry and keeps only the latest recovery through history reload", () => {
    const rejected = {
      tid: 1,
      nonce: "rejected",
      content: [{ type: "text", text: "follow-up" }],
      createdAt: 1,
    };
    outbox.add(rejected);
    outbox.add({
      ...rejected,
      content: [],
      recoveredDraft: "draft with follow-up",
    });
    expect(outbox.all()).toMatchObject([
      {
        nonce: "rejected",
        content: [],
        recoveredDraft: "draft with follow-up",
      },
    ]);

    const recovered = {
      ...rejected,
      nonce: "edit",
      content: [],
      recoveredDraft: "",
    };
    outbox.add(recovered);
    outbox.add({ ...rejected, nonce: "unknown" });
    outbox.removeForTask(1, true);

    expect(outbox.all()).toEqual([recovered]);
    outbox.removeForTask(1);
    expect(outbox.all()).toEqual([]);
  });
});
