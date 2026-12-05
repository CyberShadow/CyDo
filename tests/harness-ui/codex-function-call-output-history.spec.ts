import { withBackendProcess } from "../lib/backend";
import type { SpawnOptions } from "node:child_process";
import { test as base, expect } from "../playwright-fixtures";
import {
  cpSync,
  mkdirSync,
  rmSync,
  symlinkSync,
  writeFileSync,
} from "fs";
import { codexRolloutRecordsIfPresent } from "../lib/history";
import { currentTaskTid } from "./fixtures";

type RestartableBackend = {
  baseURL: string;
  codexHome: string;
  dbPath: string;
  restart: () => Promise<void>;
};

function backendOptions(
  workDir: string,
  workerHome: string,
  codexHome: string,
): SpawnOptions {
  return {
    cwd: workDir,
    env: {
      ...process.env,
      CYDO_AUTH: "disabled",
      HOME: workerHome,
      CODEX_HOME: codexHome,
      XDG_DATA_HOME: `${workDir}/data`,
    },
    stdio: ["ignore", "inherit", "inherit"],
  };
}

async function waitForTaskOutput(tid: number, backend: RestartableBackend, marker: string) {
  let output: string;
  await expect.poll(() => {
    const records = codexRolloutRecordsIfPresent(tid, backend.dbPath, backend.codexHome);
    if (!records) return false;
    const outputIndex = records.findIndex(
      (row) =>
        row.type === "response_item" &&
        row.payload.type === "function_call_output" &&
        typeof row.payload.output === "string" &&
        row.payload.output.includes(marker),
    );
    if (outputIndex < 0) return false;
    const complete = records.slice(outputIndex + 1).some(
      (row) => row.type === "event_msg" && row.payload.type === "task_complete",
    );
    if (complete) output = records[outputIndex].payload.output;
    return complete;
  }).toBe(true);
  return output!;
}

const test = base.extend<{ restartableBackend: RestartableBackend }>({
  restartableBackend: async ({}, use) => {
    const workDir = "/tmp/cydo-codex-history";
    const workerHome = `${workDir}/home`;
    const codexHome = `${workDir}/codex-home`;

    rmSync(workDir, { recursive: true, force: true });
    mkdirSync(`${workDir}/data`, { recursive: true });
    symlinkSync("/tmp/cydo-test-workspace/defs", `${workDir}/defs`);
    mkdirSync(`${workerHome}/.config/cydo`, { recursive: true });
    cpSync(
      "/tmp/playwright-home/.config/cydo/config.yaml",
      `${workerHome}/.config/cydo/config.yaml`,
    );
    mkdirSync(codexHome, { recursive: true });
    mkdirSync(`${codexHome}/shell_snapshots`, { recursive: true });
    writeFileSync(
      `${codexHome}/config.toml`,
      `model = "codex-mini-latest"
model_provider = "cydo-mock"
approval_policy = "never"
sandbox_mode = "danger-full-access"

[model_providers.cydo-mock]
name = "CyDo mock OpenAI"
base_url = "http://127.0.0.1:9000/v1"
wire_api = "responses"
requires_openai_auth = false
supports_websockets = false
`,
    );

    const baseURL = "http://localhost:3940";
    const dbPath = `${workDir}/data/cydo/cydo.db`;
    await withBackendProcess(
      backendOptions(workDir, workerHome, codexHome),
      ({ restart }) => use({ baseURL, codexHome, dbPath, restart }),
      { baseURL },
    );
  },

  baseURL: async ({ restartableBackend }, use) => {
    await use(restartableBackend.baseURL);
  },
});

// Checks the native Codex function-call result used for the task error.
test(
  "live invalid child task_type returns structured task error payload",
  { tag: "@codex-only" },
  async ({ page, restartableBackend }) => {
    await page.goto("/");
    await page.locator('a[title="New task"]').first().click();

    const input = page.locator(".input-textarea:visible").first();
    await expect(input).toBeEnabled();

    await input.fill("call task invalid_type reproduce the bug");
    await page.locator(".btn-send:visible").first().click();

    const toolError = "Task type 'invalid_type' is not in creatable_tasks";
    const taskTool = page.locator(".tool-call").filter({
      has: page.locator(".tool-name", { hasText: "Task" }),
    });
    await expect(taskTool).toContainText(toolError);
    const taskText = await taskTool.innerText();
    expect(taskText).not.toContain("0: T");

    const invalidTaskOutput = await waitForTaskOutput(
      currentTaskTid(page),
      restartableBackend,
      "not in creatable_tasks",
    );
    expect(invalidTaskOutput).toContain('"error"');
  },
);

// Codex only: checks Codex Responses tool payloads and their rollout
// representation (856829e1).
test(
  "codex history replay renders live task output from organic rollout",
  { tag: "@codex-only" },
  async ({ page, restartableBackend }) => {
    await page.goto("/");
    await page.locator('a[title="New task"]').first().click();

    const input = page.locator(".input-textarea:visible").first();
    await expect(input).toBeEnabled();

    const markdownItem = "Organic rollout markdown item";
    await input.fill(`call task research reply with "1. ${markdownItem}"`);
    await page.locator(".btn-send:visible").first().click();

    const taskTool = page.locator(".tool-call").filter({
      has: page.locator(".tool-name", { hasText: "Task" }),
    });
    await expect(
      taskTool.locator('[data-testid="tool-result"] a[data-testid="cydo-task-spec-open"]').first(),
    ).toBeVisible();
    await expect(taskTool).toContainText(markdownItem);
    await expect(
      taskTool.locator(".text-content ol li", {
        hasText: markdownItem,
      }),
    ).toBeVisible();

    const taskUrl = page.url();
    await waitForTaskOutput(currentTaskTid(page), restartableBackend, markdownItem);

    await restartableBackend.restart();
    await page.goto(taskUrl);

    const replayedTaskTool = page.locator(".tool-call").filter({
      has: page.locator(".tool-name", { hasText: "Task" }),
    });
    await expect(
      replayedTaskTool.locator('[data-testid="tool-result"] a[data-testid="cydo-task-spec-open"]').first(),
    ).toBeVisible();
    await expect(replayedTaskTool).toContainText(markdownItem);
    await expect(
      replayedTaskTool.locator(".text-content ol li", {
        hasText: markdownItem,
      }),
    ).toBeVisible();
    await expect(replayedTaskTool).not.toContainText("Wall time:");
  },
);
