import { spawn, type ChildProcess } from "node:child_process";
import { once } from "node:events";
import { existsSync, readFileSync } from "node:fs";
import { expect, test } from "../playwright-fixtures";
import { backendMarker, withBackend } from "../lib/backend";

test("a shutdown timeout leaves time to reap a marked process outside the backend group", async () => {
  let stragglerPid: number | undefined;
  const signals: (NodeJS.Signals | number | undefined)[] = [];
  let processesAliveAtRetry = false;

  const log = "/tmp/cydo-backend/backend.log";
  let proc: ChildProcess | undefined;
  let exit: { code: number | null; signal: NodeJS.Signals | null } | undefined;
  let ready = false;
  const setupFailure = (what: string, cause?: unknown) =>
    new Error(
      `${what}; backend exit ${exit ? `${exit.code}/${exit.signal}` : "not observed"}\n` +
        `--- backend stderr ---\n${existsSync(log) ? readFileSync(log, "utf8") : ""}`,
      { cause },
    );

  try {
    await withBackend(
      {},
      async (backend) => {
        ready = true;
        const pid = backend.pid;
        process.kill(pid, "SIGSTOP");
        let shutdownStarted = false;
        try {
          const straggler = spawn(process.execPath, ["-e", "setInterval(() => {}, 1000)"], {
            detached: true,
            stdio: "ignore",
            env: { ...process.env, CYDO_TEST_BACKEND_ID: backendMarker(proc!) },
          });
          await once(straggler, "spawn");
          stragglerPid = straggler.pid;
          const exited = once(straggler, "exit");

          shutdownStarted = true;
          const outcome = await backend.stop().then(() => undefined, (error: unknown) => error);
          if (!(outcome instanceof Error) ||
              outcome.message !== `Backend ${pid} exceeded the 2s shutdown timeout`)
            throw setupFailure("Backend exited instead of staying stopped until the deadline", outcome);
          expect(outcome.cause).toBeUndefined();
          expect(exit).toEqual({ code: null, signal: "SIGKILL" });
          await expect(exited).resolves.toEqual([null, "SIGKILL"]);
        } finally {
          if (!shutdownStarted && exit === undefined) process.kill(pid, "SIGCONT");
        }
      },
      {
        logPath: log,
        // Kept window: the shutdown deadline is the subject under test, and the backend is SIGSTOPped so load cannot satisfy it early or late.
        shutdownHangTimeout: 2_000,
        escalationWait: 1_000,
        onSpawn(child) {
          proc = child;
          child.once("exit", (code, signal) => {
            exit = { code, signal };
          });
          const kill = child.kill.bind(child);
          child.kill = (signal) => {
            signals.push(signal);
            if (signals.length === 2 && stragglerPid !== undefined) {
              try {
                process.kill(child.pid!, 0);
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
  } catch (error) {
    if (!ready) throw setupFailure("Backend did not become ready", error);
    throw error;
  }

  expect(signals).toEqual(["SIGTERM", "SIGTERM"]);
  expect(processesAliveAtRetry).toBe(true);
});
