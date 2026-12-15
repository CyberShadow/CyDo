import { spawn } from "node:child_process";
import { once } from "node:events";
import { readFileSync } from "node:fs";
import { expect, test } from "../playwright-fixtures";
import { withBackendProcess } from "../lib/backend";

test("a shutdown timeout leaves time to reap a marked process outside the backend group", async () => {
  let stragglerPid: number | undefined;
  const signals: (NodeJS.Signals | number | undefined)[] = [];
  let processesAliveAtRetry = false;

  await withBackendProcess(
    { stdio: "ignore" },
    async (backend) => {
      const pid = backend.pid;
      let marker: string | undefined;
      // Stopping before exec can leave /proc exposing the inherited environment.
      await expect.poll(() => {
        marker = readFileSync(`/proc/${pid}/environ`, "utf8")
          .split("\0")
          .find((entry) => entry.startsWith("CYDO_TEST_BACKEND_ID="));
        return marker;
      }).toBeDefined();

      process.kill(pid, "SIGSTOP");
      let shutdownStarted = false;
      try {
        const straggler = spawn(process.execPath, ["-e", "setInterval(() => {}, 1000)"], {
          detached: true,
          stdio: "ignore",
          env: { ...process.env, CYDO_TEST_BACKEND_ID: marker!.split("=")[1] },
        });
        await once(straggler, "spawn");
        stragglerPid = straggler.pid;
        const exited = once(straggler, "exit");

        shutdownStarted = true;
        await expect(backend.stop()).rejects.toMatchObject({
          message: `Backend ${pid} exceeded the 2s shutdown timeout`,
          cause: undefined,
        });
        await expect(exited).resolves.toEqual([null, "SIGKILL"]);
      } finally {
        if (!shutdownStarted) process.kill(pid, "SIGCONT");
      }
    },
    {
      // Kept window: the shutdown deadline is the subject under test, and the backend is SIGSTOPped so load cannot satisfy it early or late.
      shutdownHangTimeout: 2_000,
      escalationWait: 1_000,
      onSpawn(proc) {
        const kill = proc.kill.bind(proc);
        proc.kill = (signal) => {
          signals.push(signal);
          if (signals.length === 2 && stragglerPid !== undefined) {
            try {
              process.kill(proc.pid!, 0);
              process.kill(stragglerPid, 0);
              processesAliveAtRetry = true;
            } catch {
              processesAliveAtRetry = false;
            }
          }
          return kill(signal);
        };
      },
    },
  );

  expect(signals).toEqual(["SIGTERM", "SIGTERM"]);
  expect(processesAliveAtRetry).toBe(true);
});
