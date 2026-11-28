import { ChildProcess } from "node:child_process";
import { setImmediate } from "node:timers/promises";
import { expect, test } from "../playwright-fixtures";
import { withBackend } from "../lib/backend";

test("aborting the caller budget during stop preserves the backend shutdown grace period", async () => {
  const budget = new AbortController();
  const deadline = new Error("Caller budget expired");
  const shutdownSignals: Array<NodeJS.Signals | number | undefined> = [];

  await expect(withBackend({}, async (backend) => {
    const pid = backend.pid;
    const kill = ChildProcess.prototype.kill;
    let resume: Promise<void> | undefined;
    process.kill(pid, "SIGSTOP");
    ChildProcess.prototype.kill = function (this: ChildProcess, signal) {
      const sent = kill.call(this, signal);
      if (this.pid === pid && signal === "SIGTERM") {
        shutdownSignals.push(signal);
        if (shutdownSignals.length === 1) {
          budget.abort(deadline);
          // Keep the backend stopped until the abort's promise continuations run.
          resume = setImmediate().then(() => {
            kill.call(this, "SIGCONT");
          });
        }
      }
      return sent;
    };
    try {
      await backend.stop();
    } finally {
      ChildProcess.prototype.kill = kill;
      if (resume) await resume;
      else process.kill(pid, "SIGCONT");
    }
  }, { budget: budget.signal })).rejects.toBe(deadline);

  expect(shutdownSignals).toEqual(["SIGTERM"]);
});
