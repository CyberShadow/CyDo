import { execFileSync, spawn, type ChildProcess } from "node:child_process";
import { mkdirSync, symlinkSync } from "node:fs";
import { join } from "node:path";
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

/** Send SIGTERM to a backend process group and wait for it to exit. */
export async function killBackend(proc: ChildProcess): Promise<void> {
  if (proc.exitCode !== null || proc.signalCode !== null) return;
  const exited = new Promise<void>((resolve) =>
    proc.once("exit", () => resolve()),
  );
  try {
    process.kill(-proc.pid!, "SIGTERM");
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code !== "ESRCH") throw error;
  }
  await exited;
}

export type BackendAuth =
  | { mode: "disabled" }
  | { mode: "locked" }
  | { mode: "password"; password: string };

export async function withBackend<T>(
  backendEnv: Record<string, string>,
  run: (backend: TestBackend) => Promise<T>,
  { auth = { mode: "disabled" }, cydoConfig }: {
    auth?: BackendAuth;
    cydoConfig?: string;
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
          const res = await fetch(baseURL);
          if (res.ok || res.status < 500) {
            ready = true;
            return proc;
          }
        } catch {
          // not ready yet
        }
        if (proc.exitCode !== null || proc.signalCode !== null) {
          throw new Error(`CyDo backend exited before readiness: ${proc.signalCode ?? proc.exitCode}`);
        }
        await new Promise((r) => setTimeout(r, pollInterval));
      }
      throw new Error(`Backend did not become ready within ${READY_TIMEOUT_MS}ms`);
    } finally {
      if (!ready && proc.exitCode === null && proc.signalCode === null) {
        await killBackend(proc);
      }
    }
  };

  const stop = async (proc: ChildProcess) => {
    // SIGTERM the process group and wait for exit.
    // Acceptable outcomes:
    //   - clean exit (code === 0, signal === null) — backend handled SIGTERM.
    //   - terminated by SIGTERM (signal === "SIGTERM", code === null) — kernel
    //     delivered the signal before the backend's handler ran, or the handler
    //     re-raised. Both are normal.
    // Any other exit (non-zero code, or any other signal) indicates an abnormal
    // shutdown — including uncaught Throwables escaping main() (which exit with
    // a non-zero code and no signal).
    if (proc.exitCode === null && proc.signalCode === null) {
      await killBackend(proc);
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
  try {
    return await run({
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
        await stop(proc);
        proc = await start();
      },
    });
  } finally {
    await stop(proc);
  }
}
