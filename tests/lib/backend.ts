import { execFileSync, spawn, type ChildProcess } from "node:child_process";
import { mkdirSync, symlinkSync } from "node:fs";
import { join } from "node:path";
import { setTimeout as delay } from "node:timers/promises";
import { writeTestConfig } from "./config";

export interface TestBackend {
  port: number;
  baseURL: string;
  pid: number;
  wsDir: string;
  cwd: string;
  env: NodeJS.ProcessEnv;
  executable: string;
  controlSocket: string;
  restart: () => Promise<void>;
}

/** Stop the leader and kill leftover group members. Return cleanup details on budget expiry. */
export async function killBackend(
  proc: ChildProcess,
  budget?: AbortSignal,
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
    signalGroup("SIGTERM");
    const expired = await waitForExit(budget);
    if (!expired) {
      signalGroup("SIGKILL");
      return false;
    }

    try {
      signalGroup("SIGKILL");
      if (await waitForExit(AbortSignal.timeout(10_000)))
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
    `Backend teardown exceeded the 600000 ms timeout; killed process group ${pgid}`,
  );
}

export type BackendAuth =
  | { mode: "disabled" }
  | { mode: "locked" }
  | { mode: "password"; password: string };

export async function withBackend<T>(
  backendEnv: Record<string, string>,
  run: (backend: TestBackend) => Promise<T>,
  { auth = { mode: "disabled" }, cydoConfig, budget }: {
    auth?: BackendAuth;
    cydoConfig?: string;
    budget?: AbortSignal;
  } = {},
): Promise<T> {
  const workDir = "/tmp/cydo-backend";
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

  const baseURL = "http://localhost:3940";
  const start = async () => {
    const proc = spawn(cydo, [], {
      detached: true,
      cwd: workDir,
      env,
      stdio: ["ignore", "inherit", "inherit"],
    });

    // Poll for readiness
    const READY_TIMEOUT_MS = 60_000;
    const pollInterval = 500;
    const maxAttempts = READY_TIMEOUT_MS / pollInterval;
    let ready = false;
    try {
      for (let i = 0; i < maxAttempts; i++) {
        try {
          const res = await fetch(baseURL, { signal: budget });
          await res.body?.cancel();
          if (res.ok || res.status < 500) {
            ready = true;
            return proc;
          }
        } catch {
          budget?.throwIfAborted();
        }
        if (proc.exitCode !== null || proc.signalCode !== null) {
          throw new Error(`CyDo backend exited before readiness: ${proc.signalCode ?? proc.exitCode}`);
        }
        await delay(pollInterval, undefined, { signal: budget });
      }
      throw new Error(`Backend did not become ready within ${READY_TIMEOUT_MS}ms`);
    } catch (error) {
      if (budget?.aborted) throw budget.reason;
      throw error;
    } finally {
      if (!ready) await killBackend(proc, budget && AbortSignal.timeout(600_000));
    }
  };

  const stop = async (proc: ChildProcess, limit?: AbortSignal) => {
    // SIGTERM the process group and wait for exit.
    // Acceptable outcomes:
    //   - clean exit (code === 0, signal === null) — backend handled SIGTERM.
    //   - terminated by SIGTERM (signal === "SIGTERM", code === null) — kernel
    //     delivered the signal before the backend's handler ran, or the handler
    //     re-raised. Both are normal.
    // Any other exit (non-zero code, or any other signal) indicates an abnormal
    // shutdown — including uncaught Throwables escaping main() (which exit with
    // a non-zero code and no signal).
    const expired = await killBackend(proc, limit);
    if (expired) {
      const error = teardownTimeout(proc.pid!);
      error.cause = expired.cleanupError;
      throw error;
    }
    const { exitCode: code, signalCode: signal } = proc;
    if (signal !== null && signal !== "SIGTERM") {
      throw new Error(`Backend exited with unexpected signal: ${signal}`);
    }
    if (signal === null && code !== 0) {
      throw new Error(`Backend exited abnormally with code ${code} (no signal)`);
    }
  };

  let proc = await start();
  let onDeadline: (() => void) | undefined;
  const deadline = budget && new Promise<never>((_, reject) => {
    onDeadline = () => reject(budget.reason);
    if (budget.aborted) onDeadline();
    else budget.addEventListener("abort", onDeadline, { once: true });
  });
  let failed = false;
  try {
    const result = run({
      port: 3940,
      baseURL,
      get pid() {
        return proc.pid!;
      },
      wsDir: "/tmp/cydo-test-workspace",
      cwd: workDir,
      env,
      executable: cydo,
      controlSocket,
      restart: async () => {
        await stop(proc, budget);
        proc = await start();
      },
    });
    return await (deadline ? Promise.race([deadline, result]) : result);
  } catch (error) {
    failed = true;
    throw error;
  } finally {
    if (onDeadline) budget?.removeEventListener("abort", onDeadline);
    try {
      await stop(proc, budget && AbortSignal.timeout(600_000));
    } catch (error) {
      if (!failed) throw error;
      console.error("Backend teardown failed:", error);
    }
  }
}
