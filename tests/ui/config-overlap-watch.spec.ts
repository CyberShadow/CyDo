import { openNodeWebSocket } from "../../web/src/headless/webSocket";
import type { ErrorMessage, TaskCreatedMessage, TaskCatalogRow, TasksListMessage, TaskUpdatedMessage, WorkspacesListMessage } from "../../web/src/protocol";
import { hangTimeout } from "../../web/src/test-support/hangTimeout";
import { withBackendProcess } from "../lib/backend";
import type { SpawnOptions } from "node:child_process";
import { get as httpGet } from "node:http";
import { test, expect } from "../playwright-fixtures";
import { execFileSync } from "child_process";
import { mkdirSync, rmSync, symlinkSync, writeFileSync } from "fs";
import type { AgentType } from "../lib/agent";
import { writeTestConfig } from "../lib/config";
import type {
  NoticesListMessage,
  ProjectTaskTypesListMessage,
  TaskTypesListMessage,
} from "../../web/src/protocol";

const BACKEND_HOST = "127.0.0.1";
const BACKEND_PORT =
  process.env.CYDO_TEST_PORT ?? process.env.CYDO_LISTEN_PORT ?? "3940";
const BACKEND_URL = `http://${BACKEND_HOST}:${BACKEND_PORT}`;

function backendOptions(workDir: string, workerHome: string): SpawnOptions {
  return {
    cwd: workDir,
    env: {
      ...process.env,
      CYDO_AUTH: "disabled",
      CYDO_LISTEN_ADDRESS: BACKEND_HOST,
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

function writeConfig(
  configPath: string,
  workspaceRoot: string,
  agentType: AgentType,
): void {
  writeTestConfig(
    configPath,
    [
      `default_agent: ${agentType}`,
      "agents:",
      `  ${agentType}: { driver: ${agentType} }`,
      `  alternate: { driver: ${agentType} }`,
      "workspaces:",
      "  parent:",
      `    root: ${workspaceRoot}`,
      `    default_agent: ${agentType}`,
      "    project_discovery:",
      '      recurse_when: "{{ not is_project and depth < 2 }}"',
      "  nested:",
      `    root: ${workspaceRoot}/repo/`,
      "    default_agent: alternate",
    ].join("\n") + "\n",
  );
}

function writeConfigWithoutNested(
  configPath: string,
  workspaceRoot: string,
  agentType: AgentType,
): void {
  writeTestConfig(
    configPath,
    [
      `default_agent: ${agentType}`,
      "workspaces:",
      "  parent:",
      `    root: ${workspaceRoot}`,
      `    default_agent: ${agentType}`,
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

async function requestProjectTaskTypes(
  workspace: string,
  projectPath: string,
): Promise<ProjectTaskTypesListMessage> {
  return new Promise<ProjectTaskTypesListMessage>((resolve, reject) => {
    const ws = openNodeWebSocket(`${BACKEND_URL.replace(/^http/, "ws")}/_/ws`);
    ws.binaryType = "arraybuffer";
    let settled = false;
    const timeout = setTimeout(() => {
      settled = true;
      ws.close();
      reject(
        new Error(
          `Timed out waiting for task types for ${workspace}: ${projectPath}`,
        ),
      );
    }, hangTimeout);

    ws.addEventListener("open", () => {
      ws.send(
        JSON.stringify({
          type: "request_task_types",
          workspace,
          project_path: projectPath,
        }),
      );
    });

    ws.addEventListener("message", (ev) => {
      const msg = JSON.parse(
        decodeWebSocketData(ev.data),
      ) as ProjectTaskTypesListMessage;
      if (msg.type === "project_task_types_list") {
        settled = true;
        clearTimeout(timeout);
        ws.close();
        resolve(msg);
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

async function requestInvalidProjectTaskTypes(
  projectPath: string,
): Promise<void> {
  await new Promise<void>((resolve, reject) => {
    const ws = openNodeWebSocket(`${BACKEND_URL.replace(/^http/, "ws")}/_/ws`);
    ws.binaryType = "arraybuffer";
    let settled = false;
    const timeout = setTimeout(() => {
      settled = true;
      ws.close();
      reject(
        new Error(
          `Timed out waiting for invalid project error for ${projectPath}`,
        ),
      );
    }, hangTimeout);

    ws.addEventListener("open", () => {
      ws.send(
        JSON.stringify({
          type: "request_task_types",
          workspace: "parent",
          project_path: projectPath,
        }),
      );
    });

    ws.addEventListener("message", (ev) => {
      const msg = JSON.parse(decodeWebSocketData(ev.data)) as Partial<Pick<ErrorMessage, "type" | "message">>;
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
        new Error(
          `WebSocket error while requesting task types for ${projectPath}`,
        ),
      );
    });

    ws.addEventListener("close", () => {
      clearTimeout(timeout);
      if (!settled) reject(new Error(`WebSocket closed for ${projectPath}`));
    });
  });
}

async function requestInvalidTaskCreation(projectPath: string): Promise<void> {
  await new Promise<void>((resolve, reject) => {
    const ws = openNodeWebSocket(`${BACKEND_URL.replace(/^http/, "ws")}/_/ws`);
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
    }, hangTimeout);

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
      const msg = JSON.parse(decodeWebSocketData(ev.data)) as Partial<Pick<ErrorMessage, "type" | "message">>;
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
  agentType: AgentType,
): Promise<void> {
  await new Promise<void>((resolve, reject) => {
    const ws = openNodeWebSocket(`${BACKEND_URL.replace(/^http/, "ws")}/_/ws`);
    ws.binaryType = "arraybuffer";
    let settled = false;
    const timeout = setTimeout(() => {
      settled = true;
      ws.close();
      reject(new Error("Timed out waiting for config reload broadcast"));
    }, hangTimeout);

    ws.addEventListener("open", () => {
      writeConfigWithoutNested(configPath, workspaceRoot, agentType);
    });

    ws.addEventListener("message", (ev) => {
      const msg = JSON.parse(decodeWebSocketData(ev.data)) as Partial<Pick<WorkspacesListMessage, "type">> & {
        workspaces?: Pick<WorkspacesListMessage["workspaces"][number], "name">[];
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
  // Use node:http against the pinned literal IPv4 loopback address rather than
  // global fetch (Undici's 300s headersTimeout) or a multi-family hostname
  // (Node's 250ms autoSelectFamily attempt timer) so hangTimeout is the only
  // deadline.
  const statusCode = await new Promise<number>((resolve, reject) => {
    const req = httpGet(
      BACKEND_URL,
      {
        agent: false,
        signal: AbortSignal.timeout(hangTimeout),
      },
      (res) => {
        res.resume();
        res.once("error", reject);
        res.once("end", () => resolve(res.statusCode ?? 0));
      },
    );
    req.once("error", reject);
  });
  expect(statusCode, `GET ${BACKEND_URL} should succeed`).toBeGreaterThanOrEqual(200);
  expect(statusCode, `GET ${BACKEND_URL} should succeed`).toBeLessThan(300);
  expect(backend.exitCode, "CyDo backend should still be running").toBeNull();
}

test("config reload removing overlapping workspace does not crash project watch registration", async ({ agentType }, testInfo) => {
  const suffix = `overlap-watch-${testInfo.workerIndex}`;
  const { workDir, workerHome } = createWorkDir(suffix);
  const workspaceRoot = `/tmp/cydo-overlap-watch-${testInfo.workerIndex}`;
  const repoPath = `${workspaceRoot}/repo`;
  const configPath = `${workerHome}/.config/cydo/config.yaml`;

  rmSync(workspaceRoot, { recursive: true, force: true });
  initGitRepo(repoPath);
  mkdirSync(`${repoPath}/.cydo`, { recursive: true });
  writeFileSync(
    `${repoPath}/.cydo/task-types.yaml`,
    `task_types:
  blank:
    model_class: "{{ 'small' if agent == '${agentType}' else 'large' }}"
`,
  );
  writeFileSync(
    `${workerHome}/.config/cydo/task-types.yaml`,
    `task_types:
  blank:
    model_class: "{{ 'small' if agent == '${agentType}' else 'large' }}"
`,
  );
  writeConfig(configPath, workspaceRoot, agentType);

  try {
    await withBackendProcess(
      backendOptions(workDir, workerHome),
      async (backend) => {
        const outsidePath = `${workDir}/outside`;
        initGitRepo(outsidePath);
        mkdirSync(`${outsidePath}/.cydo`, { recursive: true });
        const ws = openNodeWebSocket(`${BACKEND_URL.replace(/^http/, "ws")}/_/ws`);
        ws.binaryType = "arraybuffer";
        const keys = [
          { workspace: "parent", project_path: repoPath, initial: "small" },
          { workspace: "nested", project_path: repoPath, initial: "large" },
          { workspace: "", project_path: repoPath, initial: "small" },
          { workspace: "", project_path: outsidePath, initial: "large" },
        ];
        const snapshots: ProjectTaskTypesListMessage[] = [];
        const globalSnapshots: TaskTypesListMessage[] = [];
        ws.addEventListener("message", (event) => {
          const message = JSON.parse(decodeWebSocketData(event.data));
          if (message.type === "project_task_types_list") snapshots.push(message);
          if (message.type === "task_types_list") globalSnapshots.push(message);
        });
        const readClasses = (key: (typeof keys)[number]) =>
          snapshots
            .filter(({ workspace, project_path }) =>
              workspace === key.workspace && project_path === key.project_path,
            )
            .map(({ entry_points }) =>
              entry_points.find(({ name }) => name === "blank")?.model_class,
            );
        try {
          writeFileSync(`${outsidePath}/.cydo/task-types.yaml`,
            "task_types: {blank: {model_class: large}}\n");
          await expect.poll(() => ws.readyState).toBe(WebSocket.OPEN);
          for (const { workspace, project_path } of keys) {
            ws.send(JSON.stringify({
              type: "request_task_types", workspace, project_path: `${project_path}/`,
            }));
          }
          for (const key of keys)
            await expect.poll(() => readClasses(key)).toEqual([key.initial]);

          for (const path of [repoPath, outsidePath])
            writeFileSync(`${path}/.cydo/task-types.yaml`,
              "task_types: {blank: {model_class: medium}}\n");
          for (const key of keys)
            await expect.poll(() => readClasses(key).at(-1)).toBe("medium");

          const scopedGlobalClasses = () =>
            globalSnapshots
              .filter(({ workspace, project_path }) => workspace === "nested" && project_path === "")
              .map(({ entry_points }) => entry_points.find(({ name }) => name === "blank")?.model_class);
          ws.send(JSON.stringify({
            type: "request_task_types", workspace: "nested", project_path: "",
          }));
          await expect.poll(scopedGlobalClasses).toEqual(["large"]);

          const previousCounts = keys.map((key) => readClasses(key).length);
          await rewriteConfigAndWaitForReload(configPath, workspaceRoot, agentType);
          await expect.poll(() => scopedGlobalClasses().at(-1)).toBe("small");
          expect(globalSnapshots.some(({ workspace, project_path }) =>
            workspace === "" && project_path === "",
          )).toBe(true);
          for (const [index, key] of keys.entries()) {
            await expect.poll(() => readClasses(key).length).toBeGreaterThan(previousCounts[index]!);
            expect(readClasses(key).at(-1)).toBe("medium");
          }

          const observer = openNodeWebSocket(ws.url);
          observer.binaryType = "arraybuffer";
          let notices: NoticesListMessage["notices"] | undefined;
          observer.addEventListener("message", (event) => {
            const message = JSON.parse(decodeWebSocketData(event.data)) as NoticesListMessage;
            if (message.type === "notices_list") notices = message.notices;
          });
          const noticeId = "task-types:entry-agents:" +
            Buffer.from("parent").toString("hex") + ":" + Buffer.from(repoPath).toString("hex");
          try {
            await expect.poll(() => notices).toBeDefined();
            writeFileSync(`${repoPath}/.cydo/task-types.yaml`,
              `task_types:
  blank:
    agent: "{{ 'ghost' }}"
`);
            await expect.poll(() => notices?.[noticeId]?.action).toContain("resolved to 'ghost'");
            ws.close();
            await expect.poll(() => notices?.[noticeId]).toBeUndefined();
          } finally {
            observer.close();
          }
        } finally {
          ws.close();
        }
        await expectBackendAlive(backend);
      },
      { baseURL: BACKEND_URL, requireCleanExit: true },
    );
  } finally {
    rmSync(workDir, { recursive: true, force: true });
    rmSync(workspaceRoot, { recursive: true, force: true });
  }
});

test("opening symlinked project then canonical project path keeps one project watch", async ({ agentType }, testInfo) => {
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
  writeConfig(configPath, realWorkspaceRoot, agentType);

  try {
    await withBackendProcess(
      backendOptions(workDir, workerHome),
      async (backend) => {
        const { project_path: symlinkResponsePath } =
          await requestProjectTaskTypes("parent", symlinkRepoPath);
        expect(symlinkResponsePath).toBe(realRepoPath);
        await expectBackendAlive(backend);

        const { project_path: realResponsePath } =
          await requestProjectTaskTypes("parent", realRepoPath);
        expect(realResponsePath).toBe(symlinkResponsePath);
        await expectBackendAlive(backend);
      },
      { baseURL: BACKEND_URL, requireCleanExit: true },
    );
  } finally {
    rmSync(workDir, { recursive: true, force: true });
    rmSync(symlinkWorkspaceRoot, { recursive: true, force: true });
    rmSync(realWorkspaceRoot, { recursive: true, force: true });
  }
});

test(
  "creating a task through a symlink emits the canonical project path",
  async ({ agentType }, testInfo) => {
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
    writeConfig(configPath, realWorkspaceRoot, agentType);

    try {
      await withBackendProcess(
        backendOptions(workDir, workerHome),
        async (backend) => {
          const tid = await new Promise<number>((resolve, reject) => {
            const ws = openNodeWebSocket(`${BACKEND_URL.replace(/^http/, "ws")}/_/ws`);
            ws.binaryType = "arraybuffer";
            let createdTid: number | undefined;
            const timeout = setTimeout(() => {
              ws.close();
              reject(new Error("Timed out waiting for task_created"));
            }, hangTimeout);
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
              const msg = JSON.parse(decodeWebSocketData(ev.data)) as Partial<Pick<TaskCreatedMessage, "type" | "tid">> | {
                type: TaskUpdatedMessage["type"];
                task?: Pick<TaskCatalogRow, "tid" | "project_path">;
              };
              if (msg.type === "task_created" && msg.tid !== undefined) {
                createdTid = msg.tid;
                return;
              }
              if (msg.type === "task_updated" && msg.task && msg.task.tid === createdTid) {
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
            const ws = openNodeWebSocket(`${BACKEND_URL.replace(/^http/, "ws")}/_/ws`);
            ws.binaryType = "arraybuffer";
            const timeout = setTimeout(() => {
              ws.close();
              reject(new Error("Timed out waiting for persisted tasks_list"));
            }, hangTimeout);
            ws.addEventListener("message", (ev) => {
              const msg = JSON.parse(decodeWebSocketData(ev.data)) as Partial<Pick<TasksListMessage, "type" | "complete">> & {
                tasks?: Pick<TaskCatalogRow, "tid" | "project_path">[];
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
        { baseURL: BACKEND_URL, requireCleanExit: true },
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
  async ({ agentType }, testInfo) => {
    const suffix = `invalid-project-watch-${testInfo.workerIndex}`;
    const { workDir, workerHome } = createWorkDir(suffix);
    const workspaceRoot = `/tmp/cydo-invalid-project-watch-${testInfo.workerIndex}`;
    const configPath = `${workerHome}/.config/cydo/config.yaml`;
    const missingProjectPath = `${workspaceRoot}/missing`;
    const regularFilePath = `${workspaceRoot}/file`;

    rmSync(workspaceRoot, { recursive: true, force: true });
    mkdirSync(workspaceRoot, { recursive: true });
    writeFileSync(regularFilePath, "file\n");
    writeConfig(configPath, workspaceRoot, agentType);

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
        { baseURL: BACKEND_URL, requireCleanExit: true },
      );
    } finally {
      rmSync(workDir, { recursive: true, force: true });
      rmSync(workspaceRoot, { recursive: true, force: true });
    }
  },
);

test("config reload disables launch on an open project route", async ({
  page,
  agentType,
}, testInfo) => {
  const { workDir, workerHome } = createWorkDir(
    `open-project-reload-${testInfo.workerIndex}`,
  );
  const workspaceRoot = `${workDir}/workspace`;
  const configPath = `${workerHome}/.config/cydo/config.yaml`;
  initGitRepo(`${workspaceRoot}/repo`);
  writeConfig(configPath, workspaceRoot, agentType);

  try {
    await withBackendProcess(
      backendOptions(workDir, workerHome),
      async () => {
        await page.goto(BACKEND_URL);
        const projectLink = page
          .locator(".workspace-group")
          .filter({ has: page.getByText("nested", { exact: true }) })
          .locator(".project-card-title")
          .first();
        await projectLink.click();
        const projectUrl = page.url();
        const composer = page.locator(".input-textarea");
        const newTaskLink = page.locator(".sidebar-new-task");
        const taskType = page.locator(".task-type-picker .task-type-row").first();
        await expect(taskType).toBeEnabled();
        await expect(composer).toBeEditable();
        await expect(newTaskLink).toBeVisible();

        await rewriteConfigAndWaitForReload(configPath, workspaceRoot, agentType);
        await expect(taskType).toBeDisabled();
        await expect(newTaskLink).toBeVisible();
        await expect(page).toHaveURL(projectUrl);
        await expect(composer).toBeEditable();

        writeConfig(configPath, workspaceRoot, agentType);
        await expect(taskType).toBeEnabled();
        await expect(composer).toBeEditable();
        await expect(newTaskLink).toBeVisible();

        await rewriteConfigAndWaitForReload(configPath, workspaceRoot, agentType);
        await expect(taskType).toBeDisabled();
        await page.keyboard.press("Control+Shift+O");
        await expect(page).toHaveURL(projectUrl);
      },
      { baseURL: BACKEND_URL, requireCleanExit: true },
    );
  } finally {
    rmSync(workDir, { recursive: true, force: true });
  }
});
