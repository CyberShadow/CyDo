import { expect, it, vi } from "vitest";
import { HistoryRequests } from "./historyRequests";

it("accepts an explicit request only after previous history completes", () => {
  const send = vi.fn();
  const capture = vi.fn();
  const requests = new HistoryRequests(send);
  requests.subscribe(1);
  expect(requests.tryExplicitReload(1, capture)).toBe(false);
  requests.start(1);
  requests.complete(1, () => {});
  expect(capture).not.toHaveBeenCalled();
  expect(requests.tryExplicitReload(1, capture)).toBe(true);
  expect(send.mock.calls).toEqual([
    [1, false],
    [1, false],
  ]);
  requests.start(1);
  requests.complete(1, () => {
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
    [1, false],
    [1, true],
    [2, false],
  ]);

  requests.start(1);
  requests.complete(1, () => {});
  expect(requests.pendingTids()).toEqual([1, 2]);

  requests.start(2);
  requests.complete(2, () => {});
  expect(requests.pendingTids()).toEqual([1]);
  requests.start(1);
  requests.complete(1, () => {});
  expect(requests.pendingTids()).toEqual([]);
});

it("rejects a history end before its start", () => {
  const requests = new HistoryRequests(vi.fn());
  requests.subscribe(7);
  expect(() => {
    requests.complete(7, vi.fn());
  }).toThrow("Unexpected history end for tid 7");
});

it("rejects a history start without a request", () => {
  const requests = new HistoryRequests(vi.fn());
  expect(() => {
    requests.start(7);
  }).toThrow("Unexpected history start for tid 7");
});

it("rejects a second start for the same history request", () => {
  const requests = new HistoryRequests(vi.fn());
  requests.subscribe(7);
  requests.start(7);
  expect(() => {
    requests.start(7);
  }).toThrow("Unexpected history start for tid 7");
});

it("drains a deleted task’s outstanding history without applying its replay", () => {
  const requests = new HistoryRequests(vi.fn());
  requests.subscribe(1);
  requests.reloadSubscribed(1);
  requests.start(1);

  requests.removeTask(1);
  expect(requests.pendingTids()).toEqual([1]);

  const finishReplay = vi.fn();
  requests.complete(1, finishReplay);
  expect(finishReplay).not.toHaveBeenCalled();
  expect(requests.pendingTids()).toEqual([1]);

  requests.reject(1, "Task history is unavailable");
  expect(requests.pendingTids()).toEqual([]);
  expect(requests.isDeleted(1)).toBe(false);
});
