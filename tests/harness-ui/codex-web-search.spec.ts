import { codexRolloutRecordsIfPresent } from "../lib/history";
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
import {
  currentTaskTid,
  enterSession,
  sendMessage,
  killSession,
  responseTimeout,
} from "./fixtures";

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

const test = base.extend<{ restartableBackend: RestartableBackend }>({
  restartableBackend: async ({}, use) => {
    const workDir = "/tmp/cydo-codex-web-search";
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

// Uses Codex’s native webSearch item and replay.
test("codex web search renders query subtitle and formatted results", { tag: "@codex-only" }, async ({
  page,
  restartableBackend,
}) => {
  // Phase 1: Live streaming
  await page.goto("/");
  await enterSession(page);
  await sendMessage(page, "web search dagster incremental pipelines");

  // Wait for WebSearch tool call to appear
  const toolCall = page.locator(".tool-call").filter({
    has: page.locator(".tool-name", { hasText: "webSearch" }),
  });
  await expect(toolCall).toBeVisible({ timeout: responseTimeout("codex") });

  // Verify query subtitle shows the search query
  await expect(toolCall.locator(".tool-subtitle")).toContainText(
    "dagster incremental pipelines",
  );

  // Verify the result was parsed by WebSearchResult component (query shown in web-search-query div)
  await expect(toolCall.locator(".web-search-query")).toBeVisible();
  // Verify no raw JSON in result (the old bug)
  await expect(toolCall).not.toContainText('"type":"web_search_call"');

  // Phase 2: History replay
  const taskUrl = page.url();
  const tid = currentTaskTid(page);
  await expect.poll(() => {
    const records = codexRolloutRecordsIfPresent(
      tid,
      restartableBackend.dbPath,
      restartableBackend.codexHome,
    );
    if (!records) return false;
    const searchIndex = records.findIndex(
      (row) =>
        row.type === "response_item" &&
        row.payload.type === "web_search_call" &&
        row.payload.action?.query?.includes("dagster incremental pipelines"),
    );
    if (searchIndex < 0) return false;
    const complete = records.slice(searchIndex + 1).some(
      (row) => row.type === "event_msg" && row.payload.type === "task_complete",
    );
    return complete;
  }).toBe(true);
  await killSession(page, "codex");

  // Restart backend to trigger history replay from rollout JSONL
  await restartableBackend.restart();
  await page.goto(taskUrl);

  // Verify the same WebSearch tool call appears from history
  const replayedToolCall = page.locator(".tool-call").filter({
    has: page.locator(".tool-name", { hasText: "webSearch" }),
  });
  await expect(replayedToolCall).toBeVisible();
  await expect(replayedToolCall.locator(".tool-subtitle")).toContainText(
    "dagster incremental pipelines",
  );
  await expect(replayedToolCall.locator(".web-search-query")).toBeVisible();
});
