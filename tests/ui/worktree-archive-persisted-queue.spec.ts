import type { TaskCreatedMessage, TaskCatalogRow } from "../../web/src/protocol";
import { taskDirPath, tasksRootForWorkDir, withBackendProcess } from "../lib/backend";
import { test as base, expect } from "../playwright-fixtures";
import type { Page } from "@playwright/test";

import type { SpawnOptions } from "child_process";
import { existsSync, mkdirSync, rmSync, symlinkSync } from "fs";
import { sendMessage, responseTimeout } from "./fixtures";

const BACKEND_URL = "http://localhost:3940";

function backendOptions(workDir: string): SpawnOptions {
  const opts: SpawnOptions = {
    cwd: workDir,
    env: {
      ...process.env,
      CYDO_AUTH: "disabled",
      XDG_DATA_HOME: `${workDir}/data`,
    },
    stdio: ["ignore", "inherit", "inherit"],
  };
  return opts;
}

async function openNewTask(page: Page): Promise<void> {
  await page.goto(`${BACKEND_URL}/`);
  await page.locator('a[title="New task"]').first().click();
  await expect(page.locator(".input-textarea:visible").first()).toBeEnabled();
}

async function createSpikeAndWaitForComplete(
  page: Page,
  taskCreatedEvents: Array<Pick<TaskCreatedMessage, "tid"> & Partial<Pick<TaskCreatedMessage, "relation_type">>>,
  taskUpdatedEvents: Array<Pick<TaskCatalogRow, "tid" | "alive">>,
): Promise<number> {
  const priorSubtaskCount = taskCreatedEvents.filter(
    (e) => e.relation_type === "subtask",
  ).length;

  await openNewTask(page);
  await sendMessage(page, "call task spike worktree-archive-test");

  await expect(async () => {
    const subtasks = taskCreatedEvents.filter((e) => e.relation_type === "subtask");
    expect(subtasks.length).toBeGreaterThan(priorSubtaskCount);
  }).toPass();

  const subtasks = taskCreatedEvents.filter((e) => e.relation_type === "subtask");
  const spikeTid = subtasks[subtasks.length - 1]!.tid;

  await expect(async () => {
    const spikeEvents = taskUpdatedEvents.filter((e) => e.tid === spikeTid);
    let seenAlive = false;
    let completed = false;
    for (const e of spikeEvents) {
      if (e.alive) seenAlive = true;
      else if (seenAlive) {
        completed = true;
        break;
      }
    }
    expect(completed).toBeTruthy();
  }).toPass();

  await page.waitForURL((url) => !url.pathname.endsWith(`/task/${spikeTid}`));

  return spikeTid;
}

const test = base;

test(
  "archive targets correct task after restart with persisted queues",
  async ({ page, agentType }) => {
    const workDir = "/tmp/cydo-backend-worktree-archive-persisted-queue";
    rmSync(workDir, { recursive: true, force: true });
    mkdirSync(`${workDir}/data`, { recursive: true });
    symlinkSync("/tmp/cydo-test-workspace/defs", `${workDir}/defs`);

    const taskCreatedEvents: Array<Pick<TaskCreatedMessage, "tid"> & Partial<Pick<TaskCreatedMessage, "relation_type">>> = [];
    const taskUpdatedEvents: Array<Pick<TaskCatalogRow, "tid" | "alive">> = [];

    try {
      await withBackendProcess(
        backendOptions(workDir),
        async (backend) => {
          await page.goto(`${BACKEND_URL}/`);

          page.on("websocket", (ws) => {
            ws.on("framereceived", (event) => {
              try {
                const data = JSON.parse(event.payload.toString());
                if (data.type === "task_created") {
                  taskCreatedEvents.push({
                    tid: data.tid,
                    relation_type: data.relation_type,
                  });
                } else if ((data.type === "task_updated" || data.type === "task_catalog_updated")) {
                  taskUpdatedEvents.push({
                    tid: data.task.tid,
                    alive: data.task.alive ?? false,
                  });
                }
              } catch {
                /* ignore non-JSON frames */
              }
            });
          });

          const spikeTidA = await createSpikeAndWaitForComplete(
            page,
            taskCreatedEvents,
            taskUpdatedEvents,
          );
          const spikeTidB = await createSpikeAndWaitForComplete(
            page,
            taskCreatedEvents,
            taskUpdatedEvents,
          );

          const tasksRoot = tasksRootForWorkDir(workDir);
          const wtDirA = `${taskDirPath(spikeTidA, tasksRoot)}/worktree`;
          const wtDirB = `${taskDirPath(spikeTidB, tasksRoot)}/worktree`;
          expect(existsSync(wtDirA)).toBe(true);
          expect(existsSync(wtDirB)).toBe(true);

          await backend.restart();

          await expect(async () => {
            await page.goto(`${BACKEND_URL}/task/${spikeTidA}`);
            await expect(page.locator(".btn-banner-archive:visible")).toHaveAttribute(
              "aria-label",
              "Archive",
            );
          }).toPass();

          await page.locator(".btn-banner-archive:visible").click();
          await expect(page.locator(".btn-banner-archive:visible")).toHaveAttribute(
            "aria-label",
            "Unarchive",
            { timeout: responseTimeout(agentType) },
          );

          expect(existsSync(wtDirA)).toBe(false);
          expect(existsSync(wtDirB)).toBe(true);
        },
        { baseURL: BACKEND_URL },
      );
    } finally {
      rmSync(workDir, { recursive: true, force: true });
    }
  },
);
