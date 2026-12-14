import { withBackendProcess } from "../lib/backend";
import type { SpawnOptions } from "node:child_process";
/**
 * Tests that history-load failures render as a visible error message
 * in the task's event stream rather than crashing the WebSocket handler.
 *
 * Covers the orphan-agent scenario: a task row referencing an agent type that
 * is not registered triggers the synthesized error path added in this commit.
 *
 * Uses a per-test backend instance following the resume.spec.ts pattern so
 * the test controls its own database and can pre-seed state before startup.
 */
import { test as base } from "../playwright-fixtures";
import { execSync } from "child_process";
import { cpSync, mkdirSync, rmSync, symlinkSync } from "fs";
import { expect } from "./fixtures";

// ---------------------------------------------------------------------------
// Restartable backend fixture (follows resume.spec.ts)
// ---------------------------------------------------------------------------

type RestartableBackend = {
  baseURL: string;
  workDir: string;
  stop: () => Promise<void>;
  start: () => Promise<void>;
};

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

const test = base.extend<{ restartableBackend: RestartableBackend }>({
  restartableBackend: async ({}, use) => {
    const workDir = "/tmp/cydo-history-error";
    const workerHome = `${workDir}/home`;

    rmSync(workDir, { recursive: true, force: true });
    mkdirSync(`${workDir}/data`, { recursive: true });
    symlinkSync("/tmp/cydo-test-workspace/defs", `${workDir}/defs`);
    mkdirSync(`${workerHome}/.config/cydo`, { recursive: true });
    cpSync(
      "/tmp/playwright-home/.config/cydo/config.yaml",
      `${workerHome}/.config/cydo/config.yaml`,
    );

    const baseURL = "http://localhost:3940";
    await withBackendProcess(
      backendOptions(workDir, workerHome),
      ({ stop, start }) => use({ baseURL, workDir, stop, start }),
      { baseURL },
    );
  },
  baseURL: async ({ restartableBackend }, use) => {
    await use(restartableBackend.baseURL);
  },
});

// ---------------------------------------------------------------------------
// Test
// ---------------------------------------------------------------------------

test(
  "orphan agent type renders error message in task stream",
  async ({ page, restartableBackend }, testInfo) => {

    // Stop the backend so we can safely modify the database.
    await restartableBackend.stop();

    // Insert a task row that references a non-existent agent type.
    // The non-empty agent_session_id causes ensureHistoryLoaded to attempt
    // loading history, which triggers the "Unknown agent type" throw.
    const dbPath = `${restartableBackend.workDir}/data/cydo/cydo.db`;
    execSync(
      `sqlite3 "${dbPath}" "` +
        `INSERT INTO tasks ` +
        `(workspace, project_path, agent_type, agent_session_id, status, title, task_type, first_submission_accepted) ` +
        `VALUES ('local', '/tmp/cydo-test-workspace', 'nonexistent', ` +
        `'fake-session-orphan', 'completed', 'orphan-agent-task', 'blank', 1);"`,
    );

    // Restart the backend with the pre-seeded row.
    await restartableBackend.start();

    // Navigate to the app and open the orphan task.
    await page.goto(restartableBackend.baseURL + "/");
    await expect(
      page.locator(".welcome-page .sidebar-item .sidebar-label", {
        hasText: "orphan-agent-task",
      }),
    ).toBeVisible();
    await page
      .locator(".welcome-page .sidebar-item .sidebar-label", { hasText: "orphan-agent-task" })
      .click();

    // The stream must contain exactly one error diagnostic block.
    const errorMsg = page.locator(".diagnostic-message.diagnostic-error");
    await expect(errorMsg).toHaveCount(1);

    // The body must mention the orphan agent name and say it is not configured.
    await expect(errorMsg).toContainText(/agent.*nonexistent.*is not configured/i);
    await expect(errorMsg.locator('[title="Edit message"]')).toHaveCount(0);
    await expect(errorMsg.locator('[title="Undo from here"]')).toHaveCount(0);
    await expect(
      page.locator(".system-message", { hasText: /Unknown message type/i }),
    ).toHaveCount(0);
    await expect(page.locator(".input-textarea:visible")).toHaveCount(0);

    // Reload deterministically re-synthesizes and replays the diagnostic; it
    // is not persisted in agent JSONL or a CyDo event journal.
    await page.reload();
    await expect(
      page.locator(".sidebar-item .sidebar-label", {
        hasText: "orphan-agent-task",
      }),
    ).toBeVisible();
    await page
      .locator(".sidebar-item .sidebar-label", { hasText: "orphan-agent-task" })
      .click();
    const errorMsgAfterReload = page.locator(".diagnostic-message.diagnostic-error");
    await expect(errorMsgAfterReload).toHaveCount(1);
    await expect(errorMsgAfterReload).toContainText(
      /agent.*nonexistent.*is not configured/i,
    );
    await expect(errorMsgAfterReload.locator('[title="Edit message"]')).toHaveCount(0);
    await expect(errorMsgAfterReload.locator('[title="Undo from here"]')).toHaveCount(0);
    await expect(
      page.locator(".system-message", { hasText: /Unknown message type/i }),
    ).toHaveCount(0);
    await expect(page.locator(".input-textarea:visible")).toHaveCount(0);
  },
);
