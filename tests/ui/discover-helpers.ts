import type { SpawnOptions } from "node:child_process";
import { execFileSync } from "child_process";

import { mkdirSync, rmSync, symlinkSync, writeFileSync } from "fs";

export const BACKEND_URL = "http://localhost:3940";

export function backendOptions(
  workDir: string,
  workerHome: string,
): SpawnOptions {
  return {
    detached: true,
    cwd: workDir,
    env: {
      ...process.env,
      CYDO_AUTH: "disabled",
      HOME: workerHome,
      XDG_DATA_HOME: `${workDir}/data`,
    },
    stdio: ["ignore", "inherit", "inherit"],
  };
}

/** Create the standard per-test backend work directory layout. */
export function createWorkDir(suffix: string): { workDir: string; workerHome: string } {
  const workDir = `/tmp/cydo-backend-${suffix}`;
  const workerHome = `${workDir}/home`;
  rmSync(workDir, { recursive: true, force: true });
  mkdirSync(`${workDir}/data`, { recursive: true });
  // The defs directory is required by the backend (task type definitions).
  symlinkSync("/tmp/cydo-test-workspace/defs", `${workDir}/defs`);
  mkdirSync(`${workerHome}/.config/cydo`, { recursive: true });
  return { workDir, workerHome };
}

/** Initialize a minimal git repository at the given path. */
export function initGitRepo(dir: string): void {
  mkdirSync(dir, { recursive: true });
  execFileSync("git", ["init", "-q"], { cwd: dir });
  execFileSync("git", ["-C", dir, "config", "user.email", "test@test"]);
  execFileSync("git", ["-C", dir, "config", "user.name", "Test"]);
  writeFileSync(`${dir}/README.md`, "test\n");
  execFileSync("git", ["-C", dir, "add", "."]);
  execFileSync("git", ["-C", dir, "commit", "-qm", "init"]);
}
