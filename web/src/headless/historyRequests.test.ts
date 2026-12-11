import { expect, it, vi } from "vitest";
import { HistoryRequests } from "./historyRequests";

function start(requests: HistoryRequests, tid: number) {
  requests.receive({
    type: "task_history_start",
    outline: [],
    tid,
    total: 0,
    window_start: 0,
    history_length: 0,
    user_before_window: false,
    epoch: "test",
    generation: 1,
  });
}

function end(
  requests: HistoryRequests,
  tid: number,
  beforeSettlement?: () => void,
) {
  requests.receive({ type: "task_history_end", tid });
  beforeSettlement?.();
  requests.settled(tid);
}

function reject(requests: HistoryRequests, tid: number, message: string) {
  requests.receive({
    type: "error",
    operation: "request_history",
    tid,
    message,
  });
  requests.settled(tid, message);
}

it("accepts an explicit request only after previous history completes", () => {
  const send = vi.fn();
  const capture = vi.fn();
  const requests = new HistoryRequests(send);
  requests.subscribe(1);
  expect(requests.tryExplicitReload(1, capture)).toBe(false);
  start(requests, 1);
  end(requests, 1, () => {});
  expect(capture).not.toHaveBeenCalled();
  expect(requests.tryExplicitReload(1, capture)).toBe(true);
  expect(send.mock.calls).toEqual([
    [1, true, undefined],
    [1, false, undefined],
  ]);
  start(requests, 1);
  end(requests, 1, () => {
    expect(capture).not.toHaveBeenCalled();
  });
  expect(capture).toHaveBeenCalledOnce();
  expect(requests.pendingTids()).toEqual([]);
});

it("sends overlapping server reloads without attributing their replies", () => {
  const send = vi.fn();
  const requests = new HistoryRequests(send);
  requests.subscribe(1);
  requests.reloadSubscribed(1);
  requests.subscribe(2);
  requests.subscribe(2);
  expect(send.mock.calls).toEqual([
    [1, true, undefined],
    [1, false, undefined],
    [2, true, undefined],
  ]);

  start(requests, 1);
  end(requests, 1, () => {});
  expect(requests.pendingTids()).toEqual([1, 2]);

  start(requests, 2);
  end(requests, 2, () => {});
  expect(requests.pendingTids()).toEqual([1]);
  start(requests, 1);
  end(requests, 1, () => {});
  expect(requests.pendingTids()).toEqual([]);
});

it("captures an explicit reload only when an overlapping server reload's reply settles", () => {
  const send = vi.fn();
  const capture = vi.fn();
  const requests = new HistoryRequests(send);
  requests.subscribe(1);
  start(requests, 1);
  end(requests, 1, () => {});

  expect(requests.tryExplicitReload(1, capture)).toBe(true);
  requests.reloadSubscribed(1);
  expect(send.mock.calls).toEqual([
    [1, true, undefined],
    [1, false, undefined],
    [1, false, undefined],
  ]);

  start(requests, 1);
  end(requests, 1, () => {});
  expect(capture).not.toHaveBeenCalled();
  expect(requests.pendingTids()).toEqual([1]);

  start(requests, 1);
  end(requests, 1, () => {
    expect(capture).not.toHaveBeenCalled();
  });
  expect(capture.mock.calls).toEqual([[undefined]]);
  expect(requests.pendingTids()).toEqual([]);
});

it("captures a final successful reply after an overlapping history error", () => {
  const capture = vi.fn();
  const requests = new HistoryRequests(vi.fn());
  expect(requests.tryExplicitReload(1, capture)).toBe(true);
  requests.reloadSubscribed(1);

  reject(requests, 1, "boom");
  expect(capture).not.toHaveBeenCalled();

  start(requests, 1);
  end(requests, 1, () => {});
  expect(capture.mock.calls).toEqual([[undefined]]);
});

it("captures a final history error after an overlapping successful reply", () => {
  const capture = vi.fn();
  const requests = new HistoryRequests(vi.fn());
  expect(requests.tryExplicitReload(1, capture)).toBe(true);
  requests.reloadSubscribed(1);

  start(requests, 1);
  end(requests, 1, () => {});
  expect(capture).not.toHaveBeenCalled();

  reject(requests, 1, "boom");
  expect(capture.mock.calls).toEqual([["boom"]]);
});

it("rejects a history end before its start", () => {
  const requests = new HistoryRequests(vi.fn());
  requests.subscribe(7);
  expect(() => {
    end(requests, 7, vi.fn());
  }).toThrow("Unexpected history end for tid 7");
});

it("rejects a history start without a request", () => {
  const requests = new HistoryRequests(vi.fn());
  expect(() => {
    start(requests, 7);
  }).toThrow("Unexpected history start for tid 7");
});

it("rejects a second start for the same history request", () => {
  const requests = new HistoryRequests(vi.fn());
  requests.subscribe(7);
  start(requests, 7);
  expect(() => {
    start(requests, 7);
  }).toThrow("Unexpected history start for tid 7");
});

it("drains a deleted task’s outstanding history without applying its replay", () => {
  const requests = new HistoryRequests(vi.fn());
  requests.subscribe(1);
  requests.reloadSubscribed(1);
  start(requests, 1);

  requests.removeTask(1);
  expect(requests.pendingTids()).toEqual([1]);

  end(requests, 1, () => {
    expect(requests.isDeleted(1)).toBe(true);
  });
  expect(requests.pendingTids()).toEqual([1]);

  reject(requests, 1, "Task history is unavailable");
  expect(requests.pendingTids()).toEqual([]);
  expect(requests.isDeleted(1)).toBe(false);
});
