import { expect, it, vi } from "vitest";
import { HistoryRequests } from "./historyRequests";

it("completes concurrent explicit reloads only after their replay", () => {
  const send = vi.fn();
  const requests = new HistoryRequests(send);
  requests.subscribe(1);
  const first = requests.reload(1);
  const second = requests.reload(1);

  expect(send.mock.calls).toEqual([[1]]);
  requests.start(1);
  requests.complete(1, () => {});
  expect([first(), second()]).toEqual([false, false]);
  expect(send.mock.calls).toEqual([[1], [1]]);

  requests.start(1);
  requests.complete(1, () => {
    expect([first(), second()]).toEqual([false, false]);
  });
  expect([first(), second()]).toEqual([true, true]);
  expect(requests.pendingTids()).toEqual([]);
  expect(() => {
    requests.complete(1, () => {});
  }).toThrow("Unexpected history end");
});

it("queues a server reload during a replay and tracks other tasks independently", () => {
  const send = vi.fn();
  const requests = new HistoryRequests(send);
  const explicit = requests.reload(1);
  requests.reload(1); // task_reload received during the explicit replay
  requests.subscribe(2);
  requests.subscribe(2);

  expect(send.mock.calls).toEqual([[1], [2]]);
  requests.start(1);
  requests.complete(1, () => {});
  expect(explicit()).toBe(true);
  expect(requests.pendingTids()).toEqual([1, 2]);

  requests.start(2);
  requests.complete(2, () => {});
  expect(requests.pendingTids()).toEqual([1]);
  requests.start(1);
  requests.complete(1, () => {});
  expect(requests.pendingTids()).toEqual([]);
  expect(send.mock.calls).toEqual([[1], [2], [1]]);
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
