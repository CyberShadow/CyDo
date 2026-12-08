import { execFileSync } from "node:child_process";
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import { hangTimeout } from "../test-support/hangTimeout";
import { LatestOnlyRunner } from "./latestOnlyRunner";

beforeEach(() => vi.useFakeTimers());
afterEach(() => vi.useRealTimers());

function deferred() {
  let resolve!: () => void;
  const promise = new Promise<void>((done) => {
    resolve = done;
  });
  return { promise, resolve };
}

function heldJob(runner: LatestOnlyRunner) {
  const { promise, resolve } = deferred();
  runner.submit(() => promise);
  return resolve;
}

it("starts an idle job synchronously", () => {
  const runner = new LatestOnlyRunner();
  const job = vi.fn(async () => {});
  runner.submit(job);
  expect(job).toHaveBeenCalledOnce();
});

it("starts only the latest queued job after the cooldown", async () => {
  const runner = new LatestOnlyRunner();
  const release = heldJob(runner);
  const superseded = vi.fn(async () => {});
  const latest = vi.fn(async () => {});
  runner.submit(superseded);
  runner.submit(superseded);
  runner.submit(latest);
  release();
  await Promise.resolve();
  expect(superseded).not.toHaveBeenCalled();
  expect(latest).not.toHaveBeenCalled();

  await vi.advanceTimersToNextTimerAsync();
  expect(superseded).not.toHaveBeenCalled();
  expect(latest).toHaveBeenCalledOnce();
});

it("runs a job submitted during cooldown without overlapping jobs", async () => {
  const runner = new LatestOnlyRunner();
  const first = deferred();
  const second = deferred();
  let running = 0;
  const job = (pending: Promise<void>) => async () => {
    expect(++running).toBe(1);
    await pending;
    running--;
  };
  runner.submit(job(first.promise));
  first.resolve();
  await Promise.resolve();
  await Promise.resolve();

  const duringCooldown = vi.fn(job(second.promise));
  runner.submit(duringCooldown);
  expect(duringCooldown).not.toHaveBeenCalled();
  await vi.advanceTimersToNextTimerAsync();
  expect(duringCooldown).toHaveBeenCalledOnce();
  const afterSecond = vi.fn(job(Promise.resolve()));
  runner.submit(afterSecond);
  expect(afterSecond).not.toHaveBeenCalled();
  second.resolve();
  await vi.runAllTimersAsync();
  expect(afterSecond).toHaveBeenCalledOnce();
  expect(running).toBe(0);
});

it("clears the queued job while busy", async () => {
  const runner = new LatestOnlyRunner();
  const release = heldJob(runner);
  const queued = vi.fn(async () => {});
  runner.submit(queued);
  runner.clear();
  release();
  await vi.runAllTimersAsync();
  expect(queued).not.toHaveBeenCalled();
});

it("drops the queued job and blocks future starts on disposal", async () => {
  const runner = new LatestOnlyRunner();
  const release = heldJob(runner);
  const queued = vi.fn(async () => {});
  runner.submit(queued);
  runner.dispose();
  release();
  await vi.runAllTimersAsync();
  const later = vi.fn(async () => {});
  runner.submit(later);
  expect(queued).not.toHaveBeenCalled();
  expect(later).not.toHaveBeenCalled();
});

it("releases the runner after a job rejects", () => {
  const moduleUrl = new URL("./latestOnlyRunner.ts", import.meta.url);
  // Observe the detached rejection without triggering Vitest's unhandled-error reporting.
  const result = execFileSync(
    process.execPath,
    [
      "--experimental-strip-types",
      "--disable-warning=MODULE_TYPELESS_PACKAGE_JSON",
      "--input-type=module",
      "--eval",
      `
        import { LatestOnlyRunner } from ${JSON.stringify(moduleUrl.href)};
        import assert from "node:assert/strict";
        import { once } from "node:events";

        const runner = new LatestOnlyRunner();
        const error = new Error("job failed");
        const rejected = once(process, "unhandledRejection");
        runner.submit(async () => { throw error; });
        const completed = new Promise((resolve) => {
          runner.submit(async () => resolve("next job ran"));
        });
        assert.equal((await rejected)[0], error);
        console.log(await completed);
      `,
    ],
    { encoding: "utf8", timeout: hangTimeout },
  );
  expect(result.trim()).toBe("next job ran");
});
