import { afterEach, expect, it, vi } from "vitest";
import { response, syntheticRow } from "../test-support/usageCapacityRows";
import { fitCapacity } from "./capacityFit";
import { startCapacityFit, type CapacityFitWorker } from "./capacityFitClient";
import {
  serveCapacityFit,
  type CapacityFitReply,
} from "./capacityFitWorkerServer";

const closeChannels: Array<() => void> = [];

afterEach(() => {
  for (const close of closeChannels.splice(0)) close();
});

const data = response(syntheticRow({ seed: 11, days: 30 }));

/** A worker over a message channel, which keeps delivering when terminated. */
function connectedWorker() {
  const { port1, port2 } = new MessageChannel();
  closeChannels.push(() => {
    port1.close();
    port2.close();
  });
  const replies: CapacityFitReply["type"][] = [];
  let answered: () => void;
  const allReplies = new Promise<void>((resolve) => (answered = resolve));
  port1.addEventListener("message", (event) => {
    replies.push((event as MessageEvent<CapacityFitReply>).data.type);
    if (replies.length === 2) answered();
  });
  const terminate = vi.fn();
  const worker: CapacityFitWorker = {
    addEventListener: port1.addEventListener.bind(port1),
    removeEventListener: port1.removeEventListener.bind(port1),
    postMessage: (request) => {
      port1.postMessage(request);
    },
    terminate,
  };
  port1.start();
  serveCapacityFit(port2);
  return { worker, port: port1, terminate, replies, allReplies };
}

function handlers() {
  return { level: vi.fn(), bands: vi.fn(), error: vi.fn() };
}

it("delivers the level before the ranges, then terminates", async () => {
  const { worker, terminate, allReplies } = connectedWorker();
  const calls = handlers();

  startCapacityFit(data, calls, worker);
  await allReplies;

  const fit = fitCapacity(data);
  expect(calls.level).toHaveBeenCalledExactlyOnceWith(fit.result);
  expect(calls.bands).toHaveBeenCalledExactlyOnceWith(fit.bands());
  expect(calls.level.mock.invocationCallOrder[0]).toBeLessThan(
    calls.bands.mock.invocationCallOrder[0]!,
  );
  expect(calls.error).not.toHaveBeenCalled();
  expect(terminate).toHaveBeenCalledOnce();
});

it("runs no handler after it is terminated", async () => {
  const { worker, terminate, allReplies } = connectedWorker();
  const calls = handlers();

  const stop = startCapacityFit(data, calls, worker);
  stop();
  await allReplies;

  expect(terminate).toHaveBeenCalledOnce();
  expect(calls.level).not.toHaveBeenCalled();
  expect(calls.bands).not.toHaveBeenCalled();
});

it.each(["error", "messageerror"])(
  "reports a worker %s to the caller",
  async (type) => {
    const { worker, port, terminate, allReplies } = connectedWorker();
    const calls = handlers();

    startCapacityFit(data, calls, worker);
    port.dispatchEvent(new Event(type));
    await allReplies;

    expect(calls.error).toHaveBeenCalledExactlyOnceWith(
      new Error("Capacity fit worker failed"),
    );
    expect(calls.level).not.toHaveBeenCalled();
    expect(terminate).toHaveBeenCalledOnce();
  },
);
