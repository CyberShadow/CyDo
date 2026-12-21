import { once } from "node:events";
import { randomUUID } from "node:crypto";
import { execFileSync, spawn, type ChildProcess, type SpawnOptions } from "node:child_process";
import { appendFileSync, existsSync, mkdirSync, readdirSync, readFileSync, rmSync, statSync, symlinkSync } from "node:fs";
import { join } from "node:path";
import { hangTimeout } from "../../web/src/test-support/hangTimeout";
import { writeTestConfig } from "./config";
import { setTimeout as delay } from "node:timers/promises";

const testWorkDir = "/tmp/cydo-backend";

export function tasksRootForWorkDir(workDir: string, workspace = "local"): string {
  return join(workDir, "data", "cydo", "tasks", workspace);
}

export const testTasksRoot = tasksRootForWorkDir(testWorkDir);

export function taskDirPath(tid: number | string, tasksRoot = testTasksRoot): string {
  return join(tasksRoot, String(tid));
}

export interface TestBackend {
  port: number;
  baseURL: string;
  readonly pid: number;
  workDir: string;
  cwd: string;
  env: NodeJS.ProcessEnv;
  executable: string;
  start(): Promise<void>;
  stop(): Promise<void>;
  crash(): Promise<void>;
  restart(args?: string[]): Promise<void>;
  resetState(): void;
  wsDir: string;
}

const trackedBackends = new WeakMap<ChildProcess, string>();

export function backendMarker(proc: ChildProcess): string {
  const marker = trackedBackends.get(proc);
  if (marker === undefined) throw new Error("Untracked backend process");
  return marker;
}

function spawnTrackedBackend(
  options: SpawnOptions,
  args: string[],
): ChildProcess {
  const marker = randomUUID();
  const proc = spawn(process.env.CYDO_BIN!, args, {
    ...options,
    detached: true,
    env: { ...(options.env ?? process.env), CYDO_TEST_BACKEND_ID: marker },
  });
  trackedBackends.set(proc, marker);
  return proc;
}

function backendStragglers(marker: string): number[] {
  const pids: number[] = [];
  const uid = process.getuid!();
  for (const entry of readdirSync("/proc")) {
    if (!/^\d+$/.test(entry)) continue;
    const path = `/proc/${entry}`;
    try {
      if (statSync(path).uid !== uid) continue;
      const env = readFileSync(`${path}/environ`, "utf8");
      if (env.split("\0").includes(`CYDO_TEST_BACKEND_ID=${marker}`))
        pids.push(Number(entry));
    } catch (error) {
      const code = (error as NodeJS.ErrnoException).code;
      if (code !== "ENOENT" && code !== "ESRCH" && code !== "EACCES")
        throw error;
    }
  }
  return pids;
}

/** Stop the leader and kill leftover group members. Reject after an expired graceful wait. */
async function killBackend(
  proc: ChildProcess,
  shutdownHangTimeout = hangTimeout,
  escalationWait = 5_000,
  mode: "stop" | "crash" = "stop",
): Promise<void> {
  const pgid = proc.pid;
  if (pgid === undefined) return;
  const kill = (pid: number) => {
    try {
      process.kill(pid, "SIGKILL");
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
    let expired = false;
    if (mode === "crash") {
      kill(-pgid);
      if (await waitForExit(AbortSignal.timeout(hangTimeout)))
        throw new Error(`Backend leader ${pgid} did not exit after SIGKILL`);
    } else {
      if (proc.exitCode === null && proc.signalCode === null)
        proc.kill("SIGTERM");
      expired = await waitForExit(AbortSignal.timeout(shutdownHangTimeout));
    }
    let cleanupError: unknown;
    try {
      let hardKill = false;
      if (expired) {
        if (proc.exitCode === null && proc.signalCode === null)
          proc.kill("SIGTERM");
        hardKill = await waitForExit(AbortSignal.timeout(escalationWait));
        if (hardKill) kill(pgid);
      }
      kill(-pgid);
      if (hardKill && await waitForExit(AbortSignal.timeout(hangTimeout)))
        throw new Error(`Backend leader ${pgid} did not exit after SIGKILL`);
      const marker = trackedBackends.get(proc);
      if (marker !== undefined) {
        const cleanupDeadline = performance.now() + hangTimeout;
        // A child that forks during enumeration only appears in the next scan.
        let emptyScan = false;
        for (;;) {
          const pids = backendStragglers(marker);
          if (emptyScan && pids.length === 0) break;
          emptyScan = pids.length === 0;
          for (const pid of pids) kill(pid);
          const remaining = cleanupDeadline - performance.now();
          if (remaining <= 0)
            throw new Error(`Backend descendants still present at teardown deadline: ${pids.join(", ")}`);
          await delay(Math.min(50, remaining));
        }
      }
    } catch (error) {
      cleanupError = error;
    }
    if (expired) {
      throw new Error(
        `Backend ${pgid} exceeded the ${shutdownHangTimeout / 1000}s shutdown timeout`,
        { cause: cleanupError },
      );
    }
    if (cleanupError !== undefined) throw cleanupError;
  } finally {
    proc.removeListener("exit", onExit!);
  }
}

export type BackendAuth =
  | { mode: "disabled" }
  | { mode: "locked" }
  | { mode: "password"; password: string };

export async function withBackend<T>(
  backendEnv: Record<string, string>,
  run: (backend: TestBackend) => Promise<T>,
  {
    auth = { mode: "disabled" },
    cydoConfig,
    budget,
    readinessRequest,
    logPath,
    shutdownHangTimeout,
    escalationWait,
    onSpawn,
  }: {
    auth?: BackendAuth;
    cydoConfig?: string;
    logPath?: string;
    shutdownHangTimeout?: number;
    escalationWait?: number;
    onSpawn?: (proc: ChildProcess) => void;
    budget?: AbortSignal;
    readinessRequest?: { path: "/_/ws"; connection: "close" };
  } = {},
): Promise<T> {
  const workDir = testWorkDir;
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
  if (auth.mode === "disabled") env.CYDO_AUTH = "disabled";
  if (auth.mode === "password")
    execFileSync(cydo, ["passwd"], { cwd: workDir, env, input: `${auth.password}\n` });

  return withBackendProcess(
    {
      cwd: workDir,
      env,
      stdio: ["ignore", "inherit", "inherit"],
    },
    (backend) => run({
      start: backend.start,
      stop: backend.stop,
      crash: backend.crash,
      restart: backend.restart,
      resetState() {
        if (backend.running) throw new Error("Stop the backend before resetting its state");
        rmSync(join(env.XDG_DATA_HOME!, "cydo"), { recursive: true, force: true });
      },
      get pid() {
        return backend.pid;
      },
      port,
      baseURL,
      wsDir,
      workDir,
      cwd: workDir,
      env,
      executable: cydo,
    }),
    {
      baseURL,
      budget,
      readinessRequest,
      requireCleanExit: true,
      shutdownHangTimeout,
      escalationWait,
      logPath,
      onSpawn,
    },
  );
}

/** Return complete lines for polling a log appended in arbitrary stderr chunks. */
export function readBackendLog(path: string): string {
  if (!existsSync(path)) return "";
  const log = readFileSync(path, "utf8");
  return log.slice(0, log.lastIndexOf("\n") + 1);
}

interface BackendLifecycle {
  readonly running: boolean;
  readonly pid: number;
  readonly exitCode: number | null;
  start(): Promise<void>;
  stop(): Promise<void>;
  crash(): Promise<void>;
  restart(args?: string[]): Promise<void>;
}

/** Scope a backend with custom launch options to the fixture callback. */
export async function withBackendProcess<T>(
  spawnOptions: SpawnOptions,
  run: (backend: BackendLifecycle) => Promise<T>,
  {
    baseURL,
    budget,
    readinessRequest,
    requireCleanExit = false,
    logPath,
    onSpawn,
    shutdownHangTimeout,
    escalationWait,
  }: {
    baseURL?: string;
    budget?: AbortSignal;
    readinessRequest?: { path: "/_/ws"; connection: "close" };
    requireCleanExit?: boolean;
    logPath?: string;
    onSpawn?: (proc: ChildProcess) => void;
    shutdownHangTimeout?: number;
    escalationWait?: number;
  } = {},
): Promise<T> {
  budget?.throwIfAborted();
  const logPaths = [logPath, process.env.CYDO_TEST_BACKEND_LOG].filter(
    (path) => path !== undefined,
  );
  if (logPaths.length) {
    const { stdio } = spawnOptions;
    if (!Array.isArray(stdio) || stdio[2] !== "inherit")
      throw new Error("Backend log capture requires inherited stderr");
    const capturedStdio = [...stdio];
    capturedStdio[2] = "pipe";
    spawnOptions = { ...spawnOptions, stdio: capturedStdio };
  }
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
  const start = async (args: string[] = []) => {
    budget?.throwIfAborted();
    if (closed) throw new Error("Backend fixture has closed");
    if (current) throw new Error("Backend is already running");
    const readyBy = performance.now() + hangTimeout;
    const proc = spawnTrackedBackend(spawnOptions, args);
    if (logPaths.length)
      proc.stderr!.on("data", (chunk: Buffer) => {
        for (const path of logPaths) appendFileSync(path, chunk);
        process.stderr.write(chunk);
      });
    const exited = new Promise<{
      code: number | null;
      signal: NodeJS.Signals | null;
    }>((resolve, reject) => {
      proc.once("error", reject);
      proc.once("exit", (code, signal) => resolve({ code, signal }));
    });
    const owned = { proc, exited };
    current = owned;
    const readiness = new AbortController();
    const readinessError = new Error(`Backend did not become ready within ${hangTimeout}ms`);
    const waitUntilReady = async () => {
      if (!baseURL) return;
      for (;;) {
        const response = await fetch(baseURL + (readinessRequest?.path ?? ""), {
          signal: readiness.signal,
          headers: readinessRequest && {
            Connection: readinessRequest.connection,
          },
        }).catch(() => undefined);
        await response?.body?.cancel();
        const remaining = readyBy - performance.now();
        if (remaining <= 0) throw readinessError;
        if (response && response.status < 500) return;
        await delay(Math.min(500, remaining), undefined, { signal: readiness.signal });
      }
    };
    try {
      const spawned = once(proc, "spawn");
      onSpawn?.(proc);
      const readinessDeadline = delay(
        Math.ceil(readyBy - performance.now()),
        undefined,
        { signal: readiness.signal },
      ).then(() => {
        throw readinessError;
      });
      await Promise.race([
        ...(deadline ? [deadline] : []),
        readinessDeadline,
        spawned.then(waitUntilReady),
        exited.then(({ code, signal }) => {
          throw new Error(`Backend exited before readiness: ${code}/${signal}`);
        }),
      ]);
    } catch (error) {
      readiness.abort();
      await terminate(owned).catch((cleanupError) => {
        console.error("Backend teardown failed:", cleanupError);
      });
      throw error;
    } finally {
      readiness.abort();
    }
  };

  const terminate = async (owned = current, mode: "stop" | "crash" = "stop") => {
    if (!owned) return;
    const { proc, exited } = owned;
    owned.shutdown ??= (async () => {
      try {
        await killBackend(proc, shutdownHangTimeout, escalationWait, mode);
        const { code, signal } = await exited;
        const abnormalExit =
          mode === "crash"
            ? signal !== "SIGKILL"
            : requireCleanExit && (code !== 0 || signal !== null);
        if (abnormalExit)
          throw new Error(`Backend exited abnormally: ${code}/${signal}`);
      } finally {
        current = undefined;
      }
    })();
    await owned.shutdown;
  };

  let failed = false;
  try {
    await start();
    const result = run({
      get running() {
        return current !== undefined;
      },
      get pid() {
        return current!.proc.pid!;
      },
      get exitCode() {
        return current!.proc.exitCode;
      },
      start,
      stop: terminate,
      crash() {
        if (!current) throw new Error("Backend is not running");
        return terminate(current, "crash");
      },
      async restart(args) {
        await terminate();
        await start(args);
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
      await terminate();
    } catch (error) {
      if (!failed) throw error;
      console.error("Backend teardown failed:", error);
    }
  }
}
