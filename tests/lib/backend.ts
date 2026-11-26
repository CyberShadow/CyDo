import { execFileSync, spawn, type ChildProcess } from "node:child_process";
import { appendFileSync, mkdirSync, symlinkSync } from "node:fs";
import { join } from "node:path";
import { writeTestConfig } from "./config";
import { setTimeout as delay } from "node:timers/promises";

export interface TestBackend {
  port: number;
  baseURL: string;
  readonly pid: number;
  workDir: string;
  cwd: string;
  env: NodeJS.ProcessEnv;
  executable: string;
  controlSocket: string;
  start(): Promise<void>;
  stop(): Promise<void>;
  restart(): Promise<void>;
  wsDir: string;
}

/** Stop the leader and kill leftover group members. Return cleanup details on budget expiry. */
export async function killBackend(
  proc: ChildProcess,
  budget?: AbortSignal,
  shutdownHangTimeout = 540_000,
  escalationWait = 5_000,
): Promise<false | { cleanupError?: unknown }> {
  const pgid = proc.pid!;
  const signalGroup = (signal: NodeJS.Signals) => {
    try {
      process.kill(-pgid, signal);
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code !== "ESRCH") throw error;
    }
  };

  let onExit: () => void;
  const exited = new Promise<false>((resolve) => {
    onExit = () => resolve(false);
    if (proc.exitCode !== null || proc.signalCode !== null) onExit();
    else proc.once("exit", onExit);
  });
  const waitForExit = async (limit?: AbortSignal) => {
    if (!limit) return exited;
    let onAbort!: () => void;
    const expired = new Promise<true>((resolve) => {
      onAbort = () => resolve(true);
      if (limit.aborted) onAbort();
      else limit.addEventListener("abort", onAbort, { once: true });
    });
    try {
      return await Promise.race([exited, expired]);
    } finally {
      limit.removeEventListener("abort", onAbort);
    }
  };

  try {
    const gracefulDeadline = AbortSignal.timeout(shutdownHangTimeout);
    if (proc.exitCode === null && proc.signalCode === null)
      proc.kill("SIGTERM");
    const expired = await waitForExit(
      budget ? AbortSignal.any([gracefulDeadline, budget]) : gracefulDeadline,
    );
    if (!expired) {
      signalGroup("SIGKILL");
      return false;
    }

    try {
      if (proc.exitCode === null && proc.signalCode === null)
        proc.kill("SIGTERM");
      const forcedTimeout = await waitForExit(AbortSignal.timeout(escalationWait));
      if (forcedTimeout) proc.kill("SIGKILL");
      signalGroup("SIGKILL");
      if (forcedTimeout && await waitForExit(AbortSignal.timeout(escalationWait)))
        throw new Error(`Backend leader ${pgid} did not exit after SIGKILL`);
      return {};
    } catch (cleanupError) {
      return { cleanupError };
    }
  } finally {
    proc.removeListener("exit", onExit!);
  }
}

function teardownTimeout(pgid: number) {
  return new Error(
    `Backend teardown exceeded the shutdown timeout; cleaned process group ${pgid}`,
  );
}

export type BackendAuth =
  | { mode: "disabled" }
  | { mode: "locked" }
  | { mode: "password"; password: string };

export async function withBackend<T>(
  backendEnv: Record<string, string>,
  run: (backend: TestBackend) => Promise<T>,
  { auth = { mode: "disabled" }, cydoConfig, budget, readinessRequest, logPath }: {
    auth?: BackendAuth;
    cydoConfig?: string;
    logPath?: string;
    budget?: AbortSignal;
    readinessRequest?: { path: "/ws"; connection: "close" };
  } = {},
): Promise<T> {
  const workDir = "/tmp/cydo-backend";
  const wsDir = "/tmp/cydo-test-workspace";
  const port = 3940;
  const baseURL = `http://localhost:${port}`;
  const runtimeDir = `${workDir}/runtime`;
  mkdirSync(`${workDir}/data`, { recursive: true });
  symlinkSync("/tmp/cydo-test-workspace/defs", `${workDir}/defs`);

  if (cydoConfig !== undefined) {
    writeTestConfig("/tmp/playwright-home/.config/cydo/config.yaml", cydoConfig);
  }

  const env: NodeJS.ProcessEnv = {
    ...process.env,
    ...backendEnv,
    XDG_DATA_HOME: `${workDir}/data`,
    XDG_RUNTIME_DIR: runtimeDir,
  };
  const cydo = process.env.CYDO_BIN!;
  const controlSocket = join(runtimeDir, "cydo", "control", "control.sock");
  if (auth.mode === "disabled") env.CYDO_AUTH = "disabled";
  if (auth.mode === "password")
    execFileSync(cydo, ["passwd"], { cwd: workDir, env, input: `${auth.password}\n` });

  let onDeadline: (() => void) | undefined;
  const deadline =
    budget &&
    new Promise<never>((_, reject) => {
      onDeadline = () => reject(budget.reason);
      if (budget.aborted) onDeadline();
      else budget.addEventListener("abort", onDeadline, { once: true });
    });
  let current:
    | {
        proc: ChildProcess;
        shutdown?: Promise<void>;
        exited: Promise<{
          code: number | null;
          signal: NodeJS.Signals | null;
        }>;
      }
    | undefined;

  let closed = false;
  const start = async () => {
    budget?.throwIfAborted();
    if (closed) throw new Error("Backend fixture has closed");
    if (current) throw new Error("Backend is already running");
    const proc = spawn(cydo, [], {
      detached: true,
      cwd: workDir,
      env,
      stdio: ["ignore", "inherit", logPath ? "pipe" : "inherit"],
    });
    if (logPath)
      proc.stderr!.on("data", (chunk: Buffer) => {
        appendFileSync(logPath, chunk);
        process.stderr.write(chunk);
      });
    const exited = new Promise<{
      code: number | null;
      signal: NodeJS.Signals | null;
    }>((resolve, reject) => {
      proc.once("error", reject);
      proc.once("exit", (code, signal) => resolve({ code, signal }));
    });
    current = { proc, exited };
    const readiness = new AbortController();
    const waitUntilReady = async () => {
      for (let attempt = 0; attempt < 120; attempt++) {
        const response = await fetch(baseURL + (readinessRequest?.path ?? ""), {
          signal: readiness.signal,
          headers: readinessRequest && {
            Connection: readinessRequest.connection,
          },
        }).catch(() => undefined);
        await response?.body?.cancel();
        if (response && response.status < 500) return;
        await delay(500, undefined, { signal: readiness.signal });
      }
      throw new Error("Backend did not become ready within 60000ms");
    };
    try {
      await Promise.race([
        ...(deadline ? [deadline] : []),
        waitUntilReady(),
        exited.then(({ code, signal }) => {
          throw new Error(`Backend exited before readiness: ${code}/${signal}`);
        }),
      ]);
    } finally {
      readiness.abort();
    }
  };

  const terminate = async (limit: AbortSignal | undefined, final: boolean) => {
    const process = current;
    if (!process) return;
    const { proc, exited } = process;
    process.shutdown ??= (async () => {
      const expired =
        proc.pid === undefined ? false : await killBackend(proc, limit);
      if (expired) {
        current = undefined;
        const timeout: Error = !final && limit?.aborted
          ? limit.reason
          : teardownTimeout(proc.pid!);
        if (expired.cleanupError !== undefined)
          timeout.cause = expired.cleanupError;
        throw timeout;
      }
      const { code, signal } = await exited;
      current = undefined;
      if (code !== 0 || signal !== null)
        throw new Error(`Backend exited abnormally: ${code}/${signal}`);
    })();
    await process.shutdown;
  };

  const stop = async () => {
    await terminate(budget, false);
    // Give agent children time to finish writing JSONL before the backend replays it.
    if (budget) await delay(5_000, undefined, { signal: budget });
  };

  let failed = false;
  try {
    await start();
    const result = run({
      port,
      baseURL,
      get pid() {
        return current!.proc.pid!;
      },
      wsDir,
      workDir,
      cwd: workDir,
      env,
      executable: cydo,
      controlSocket,
      start,
      stop,
      async restart() {
        await stop();
        await start();
      },
    });
    return await Promise.race(deadline ? [deadline, result] : [result]);
  } catch (error) {
    failed = true;
    throw error;
  } finally {
    closed = true;
    if (onDeadline) budget?.removeEventListener("abort", onDeadline);
    try {
      await terminate(budget && AbortSignal.timeout(600_000), true);
    } catch (error) {
      if (!failed) throw error;
      console.error("Backend teardown failed:", error);
    }
  }
}
