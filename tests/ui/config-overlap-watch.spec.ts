import { withBackendProcess } from "../lib/backend";
import type { SpawnOptions } from "node:child_process";
import { test, expect } from "../playwright-fixtures";
import { execFileSync } from "child_process";
import { mkdirSync, rmSync, symlinkSync, writeFileSync } from "fs";
import { writeTestConfig } from "../lib/config";

const BACKEND_PORT =
  process.env.CYDO_TEST_PORT ?? process.env.CYDO_LISTEN_PORT ?? "3940";
const BACKEND_URL = `http://localhost:${BACKEND_PORT}`;

function backendOptions(workDir: string, workerHome: string): SpawnOptions {
  return {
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

function createWorkDir(suffix: string): {
  workDir: string;
  workerHome: string;
} {
  const workDir = `/tmp/cydo-backend-${suffix}`;
  const workerHome = `${workDir}/home`;
  rmSync(workDir, { recursive: true, force: true });
  mkdirSync(`${workDir}/data`, { recursive: true });
  symlinkSync("/tmp/cydo-test-workspace/defs", `${workDir}/defs`);
  mkdirSync(`${workerHome}/.config/cydo`, { recursive: true });
  return { workDir, workerHome };
}

function initGitRepo(dir: string): void {
  mkdirSync(dir, { recursive: true });
  execFileSync("git", ["init", "-q"], { cwd: dir });
  execFileSync("git", ["-C", dir, "config", "user.email", "test@test"]);
  execFileSync("git", ["-C", dir, "config", "user.name", "Test"]);
  writeFileSync(`${dir}/README.md`, "test\n");
  execFileSync("git", ["-C", dir, "add", "."]);
  execFileSync("git", ["-C", dir, "commit", "-qm", "init"]);
}

function writeConfig(configPath: string, workspaceRoot: string): void {
  writeTestConfig(
    configPath,
    [
      "workspaces:",
      "  parent:",
      `    root: ${workspaceRoot}`,
      "    project_discovery:",
      '      recurse_when: "{{ not is_project and depth < 2 }}"',
      "  nested:",
      `    root: ${workspaceRoot}/repo/`,
    ].join("\n") + "\n",
  );
}

function writeConfigWithoutNested(
  configPath: string,
  workspaceRoot: string,
): void {
  writeTestConfig(
    configPath,
    [
      "workspaces:",
      "  parent:",
      `    root: ${workspaceRoot}`,
      "    project_discovery:",
      '      recurse_when: "{{ not is_project and depth < 2 }}"',
    ].join("\n") + "\n",
  );
}

function decodeWebSocketData(data: unknown): string {
  if (typeof data === "string") return data;
  if (data instanceof ArrayBuffer) return new TextDecoder().decode(data);
  if (ArrayBuffer.isView(data)) {
    return new TextDecoder().decode(
      new Uint8Array(data.buffer, data.byteOffset, data.byteLength),
    );
  }
  return String(data);
}

async function requestProjectTaskTypes(projectPath: string): Promise<string> {
  return new Promise<string>((resolve, reject) => {
    const ws = new WebSocket(`${BACKEND_URL.replace(/^http/, "ws")}/ws`);
    ws.binaryType = "arraybuffer";
    let settled = false;
    const timeout = setTimeout(() => {
      settled = true;
      ws.close();
      reject(new Error(`Timed out waiting for task types for ${projectPath}`));
    }, 10_000);

    ws.addEventListener("open", () => {
      ws.send(
        JSON.stringify({
          type: "request_task_types",
          project_path: projectPath,
        }),
      );
    });

    ws.addEventListener("message", (ev) => {
      const msg = JSON.parse(decodeWebSocketData(ev.data)) as {
        type?: string;
        project_path?: string;
      };
      if (
        msg.type === "project_task_types_list" &&
        msg.project_path !== undefined
      ) {
        settled = true;
        clearTimeout(timeout);
        ws.close();
        resolve(msg.project_path);
      }
    });

    ws.addEventListener("error", () => {
      settled = true;
      clearTimeout(timeout);
      reject(
        new Error(
          `WebSocket error while requesting task types for ${projectPath}`,
        ),
      );
    });

    ws.addEventListener("close", () => {
      clearTimeout(timeout);
      if (!settled) {
        reject(
          new Error(
            `WebSocket closed while requesting task types for ${projectPath}`,
          ),
        );
      }
    });
  });
}

async function requestInvalidProjectTaskTypes(projectPath: string): Promise<void> {
  await new Promise<void>((resolve, reject) => {
    const ws = new WebSocket(`${BACKEND_URL.replace(/^http/, "ws")}/ws`);
    ws.binaryType = "arraybuffer";
    let settled = false;
    const timeout = setTimeout(() => {
      settled = true;
      ws.close();
      reject(new Error(`Timed out waiting for invalid project error for ${projectPath}`));
    }, 10_000);

    ws.addEventListener("open", () => {
      ws.send(JSON.stringify({ type: "request_task_types", project_path: projectPath }));
    });

    ws.addEventListener("message", (ev) => {
      const msg = JSON.parse(decodeWebSocketData(ev.data)) as {
        type?: string;
        message?: string;
      };
      if (msg.type === "error") {
        settled = true;
        clearTimeout(timeout);
        ws.close();
        expect(msg.message).toBe("Project path must be an existing directory");
        resolve();
      }
    });

    ws.addEventListener("error", () => {
      settled = true;
      clearTimeout(timeout);
      reject(new Error(`WebSocket error while requesting task types for ${projectPath}`));
    });

    ws.addEventListener("close", () => {
      clearTimeout(timeout);
      if (!settled) reject(new Error(`WebSocket closed for ${projectPath}`));
    });
  });
}

async function requestInvalidTaskCreation(projectPath: string): Promise<void> {
  await new Promise<void>((resolve, reject) => {
    const ws = new WebSocket(`${BACKEND_URL.replace(/^http/, "ws")}/ws`);
    ws.binaryType = "arraybuffer";
    let settled = false;
    const timeout = setTimeout(() => {
      settled = true;
      ws.close();
      reject(
        new Error(
          `Timed out waiting for invalid create error for ${projectPath}`,
        ),
      );
    }, 10_000);

    ws.addEventListener("open", () => {
      ws.send(
        JSON.stringify({
          type: "create_task",
          workspace: "parent",
          project_path: projectPath,
          entry_point: "agentic",
        }),
      );
    });

    ws.addEventListener("message", (ev) => {
      const msg = JSON.parse(decodeWebSocketData(ev.data)) as {
        type?: string;
        message?: string;
      };
      if (msg.type === "error") {
        settled = true;
        clearTimeout(timeout);
        ws.close();
        expect(msg.message).toBe("Project path must be an existing directory");
        resolve();
      }
    });

    ws.addEventListener("error", () => {
      settled = true;
      clearTimeout(timeout);
      reject(
        new Error(`WebSocket error while creating task for ${projectPath}`),
      );
    });

    ws.addEventListener("close", () => {
      clearTimeout(timeout);
      if (!settled)
        reject(
          new Error(`WebSocket closed while creating task for ${projectPath}`),
        );
    });
  });
}

async function rewriteConfigAndWaitForReload(
  configPath: string,
  workspaceRoot: string,
): Promise<void> {
  await new Promise<void>((resolve, reject) => {
    const ws = new WebSocket(`${BACKEND_URL.replace(/^http/, "ws")}/ws`);
    ws.binaryType = "arraybuffer";
    let settled = false;
    const timeout = setTimeout(() => {
      settled = true;
      ws.close();
      reject(new Error("Timed out waiting for config reload broadcast"));
    }, 10_000);

    ws.addEventListener("open", () => {
      writeConfigWithoutNested(configPath, workspaceRoot);
    });

    ws.addEventListener("message", (ev) => {
      const msg = JSON.parse(decodeWebSocketData(ev.data)) as {
        type?: string;
        workspaces?: { name: string }[];
      };
      if (
        msg.type === "workspaces_list" &&
        msg.workspaces?.some((workspace) => workspace.name === "parent") &&
        !msg.workspaces.some((workspace) => workspace.name === "nested")
      ) {
        settled = true;
        clearTimeout(timeout);
        ws.close();
        resolve();
      }
    });

    ws.addEventListener("error", () => {
      settled = true;
      clearTimeout(timeout);
      reject(new Error("WebSocket error while waiting for config reload"));
    });

    ws.addEventListener("close", () => {
      clearTimeout(timeout);
      if (!settled) {
        reject(
          new Error("WebSocket closed while waiting for config reload"),
        );
      }
    });
  });
}

async function expectBackendAlive(backend: { readonly exitCode: number | null }): Promise<void> {
  await new Promise((r) => setTimeout(r, 500));
  expect(backend.exitCode, "CyDo backend should still be running").toBeNull();
}

test(
  "config reload removing overlapping workspace does not crash project watch registration",
  async ({}, testInfo) => {

    const suffix = `overlap-watch-${testInfo.workerIndex}`;
    const { workDir, workerHome } = createWorkDir(suffix);
    const workspaceRoot = `/tmp/cydo-overlap-watch-${testInfo.workerIndex}`;
    const repoPath = `${workspaceRoot}/repo`;
    const configPath = `${workerHome}/.config/cydo/config.yaml`;

    rmSync(workspaceRoot, { recursive: true, force: true });
    initGitRepo(repoPath);
    mkdirSync(`${repoPath}/.cydo`, { recursive: true });
    writeConfig(configPath, workspaceRoot);

    try {
      await withBackendProcess(
        backendOptions(workDir, workerHome),
        async (backend) => {

          await requestProjectTaskTypes(`${repoPath}/`);
          await expectBackendAlive(backend);

          await rewriteConfigAndWaitForReload(configPath, workspaceRoot);
          await requestProjectTaskTypes(repoPath);
          await expectBackendAlive(backend);
        },
        { baseURL: BACKEND_URL, readinessTimeout: 30_000 },
      );
    } finally {
      rmSync(workDir, { recursive: true, force: true });
      rmSync(workspaceRoot, { recursive: true, force: true });
    }
  },
);

test(
  "opening symlinked project then canonical project path keeps one project watch",
  async ({}, testInfo) => {
    const suffix = `symlink-watch-${testInfo.workerIndex}`;
    const { workDir, workerHome } = createWorkDir(suffix);
    const realWorkspaceRoot = `/tmp/cydo-symlink-watch-real-${testInfo.workerIndex}`;
    const symlinkWorkspaceRoot = `/tmp/cydo-symlink-watch-link-${testInfo.workerIndex}`;
    const realRepoPath = `${realWorkspaceRoot}/repo`;
    const symlinkRepoPath = `${symlinkWorkspaceRoot}/repo`;
    const configPath = `${workerHome}/.config/cydo/config.yaml`;

    rmSync(realWorkspaceRoot, { recursive: true, force: true });
    rmSync(symlinkWorkspaceRoot, { recursive: true, force: true });
    initGitRepo(realRepoPath);
    mkdirSync(`${realRepoPath}/.cydo`, { recursive: true });
    symlinkSync(realWorkspaceRoot, symlinkWorkspaceRoot);
    writeConfig(configPath, realWorkspaceRoot);

    try {
      await withBackendProcess(
        backendOptions(workDir, workerHome),
        async (backend) => {

          const symlinkResponsePath = await requestProjectTaskTypes(symlinkRepoPath);
          expect(symlinkResponsePath).toBe(realRepoPath);
          await expectBackendAlive(backend);

          const realResponsePath = await requestProjectTaskTypes(realRepoPath);
          expect(realResponsePath).toBe(symlinkResponsePath);
          await expectBackendAlive(backend);
        },
        { baseURL: BACKEND_URL, readinessTimeout: 30_000 },
      );
    } finally {
      rmSync(workDir, { recursive: true, force: true });
      rmSync(symlinkWorkspaceRoot, { recursive: true, force: true });
      rmSync(realWorkspaceRoot, { recursive: true, force: true });
    }
  },
);

test(
  "creating a task through a symlink emits the canonical project path",
  async ({}, testInfo) => {
    const suffix = `symlink-create-${testInfo.workerIndex}`;
    const { workDir, workerHome } = createWorkDir(suffix);
    const realWorkspaceRoot = `/tmp/cydo-symlink-create-real-${testInfo.workerIndex}`;
    const symlinkWorkspaceRoot = `/tmp/cydo-symlink-create-link-${testInfo.workerIndex}`;
    const realRepoPath = `${realWorkspaceRoot}/repo`;
    const symlinkRepoPath = `${symlinkWorkspaceRoot}/repo`;
    const configPath = `${workerHome}/.config/cydo/config.yaml`;

    rmSync(realWorkspaceRoot, { recursive: true, force: true });
    rmSync(symlinkWorkspaceRoot, { recursive: true, force: true });
    initGitRepo(realRepoPath);
    mkdirSync(`${realRepoPath}/.cydo`, { recursive: true });
    symlinkSync(realWorkspaceRoot, symlinkWorkspaceRoot);
    writeConfig(configPath, realWorkspaceRoot);

    try {
      await withBackendProcess(
        backendOptions(workDir, workerHome),
        async (backend) => {
          const tid = await new Promise<number>((resolve, reject) => {
            const ws = new WebSocket(`${BACKEND_URL.replace(/^http/, "ws")}/ws`);
            ws.binaryType = "arraybuffer";
            let createdTid: number | undefined;
            const timeout = setTimeout(() => {
              ws.close();
              reject(new Error("Timed out waiting for task_created"));
            }, 10_000);
            ws.addEventListener("open", () => {
              ws.send(
                JSON.stringify({
                  type: "create_task",
                  workspace: "parent",
                  project_path: symlinkRepoPath,
                  entry_point: "agentic",
                  correlation_id: "symlink-create",
                }),
              );
            });
            ws.addEventListener("message", (ev) => {
              const msg = JSON.parse(decodeWebSocketData(ev.data)) as {
                type?: string;
                tid?: number;
                task?: { tid?: number; project_path?: string };
              };
              if (msg.type === "task_created" && msg.tid !== undefined) {
                createdTid = msg.tid;
                return;
              }
              if (msg.type === "task_updated" && msg.task?.tid === createdTid) {
                clearTimeout(timeout);
                ws.close();
                expect(msg.task.project_path).toBe(realRepoPath);
                resolve(msg.task.tid);
              }
            });
            ws.addEventListener("error", () => {
              clearTimeout(timeout);
              reject(new Error("WebSocket error while creating task"));
            });
          });
          expect(tid).toBeGreaterThan(0);
          await expectBackendAlive(backend);
          await backend.restart();
          const projectPath = await new Promise<string>((resolve, reject) => {
            const ws = new WebSocket(`${BACKEND_URL.replace(/^http/, "ws")}/ws`);
            ws.binaryType = "arraybuffer";
            const timeout = setTimeout(() => {
              ws.close();
              reject(new Error("Timed out waiting for persisted tasks_list"));
            }, 10_000);
            ws.addEventListener("message", (ev) => {
              const msg = JSON.parse(decodeWebSocketData(ev.data)) as {
                type?: string;
                complete?: boolean;
                tasks?: { tid: number; project_path: string }[];
              };
              const task = msg.tasks?.find((entry) => entry.tid === tid);
              if (msg.type === "tasks_list" && task) {
                clearTimeout(timeout);
                ws.close();
                resolve(task.project_path);
                return;
              }
              if (msg.type === "tasks_list" && msg.complete === true) {
                clearTimeout(timeout);
                ws.close();
                reject(new Error(`Persisted task ${tid} was absent from tasks_list`));
              }
            });
            ws.addEventListener("error", () => {
              clearTimeout(timeout);
              reject(new Error("WebSocket error while loading persisted task"));
            });
          });
          expect(projectPath).toBe(realRepoPath);
        },
        { baseURL: BACKEND_URL, readinessTimeout: 30_000 },
      );
    } finally {
      rmSync(workDir, { recursive: true, force: true });
      rmSync(symlinkWorkspaceRoot, { recursive: true, force: true });
      rmSync(realWorkspaceRoot, { recursive: true, force: true });
    }
  },
);

test(
  "invalid project task type request does not stop backend",
  async ({}, testInfo) => {
    const suffix = `invalid-project-watch-${testInfo.workerIndex}`;
    const { workDir, workerHome } = createWorkDir(suffix);
    const workspaceRoot = `/tmp/cydo-invalid-project-watch-${testInfo.workerIndex}`;
    const configPath = `${workerHome}/.config/cydo/config.yaml`;
    const missingProjectPath = `${workspaceRoot}/missing`;
    const regularFilePath = `${workspaceRoot}/file`;

    rmSync(workspaceRoot, { recursive: true, force: true });
    mkdirSync(workspaceRoot, { recursive: true });
    writeFileSync(regularFilePath, "file\n");
    writeConfig(configPath, workspaceRoot);

    try {
      await withBackendProcess(
        backendOptions(workDir, workerHome),
        async (backend) => {

          await requestInvalidProjectTaskTypes(missingProjectPath);
          await expectBackendAlive(backend);
          await requestInvalidTaskCreation(missingProjectPath);
          await expectBackendAlive(backend);
          await requestInvalidProjectTaskTypes(regularFilePath);
          await expectBackendAlive(backend);
        },
        { baseURL: BACKEND_URL, readinessTimeout: 30_000 },
      );
    } finally {
      rmSync(workDir, { recursive: true, force: true });
      rmSync(workspaceRoot, { recursive: true, force: true });
    }
  },
);
