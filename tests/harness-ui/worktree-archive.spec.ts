import type { TaskCreatedMessage, TaskCatalogRow } from "../../web/src/protocol";
import { existsSync } from "fs";
import { execFileSync, execSync, spawnSync } from "child_process";
import { taskDirPath } from "../lib/backend";
import {
  test,
  expect,
  enterSession,
  sendMessage,
  responseTimeout,
  killSession,
} from "./fixtures";
import type { Page, AgentType } from "./fixtures";

// Codex excluded: the original Codex lane lacked worktree support
// (ceb5d5a8).
test("archive and unarchive a spike task's worktree", { tag: "@no-codex" }, async ({
  page,
  agentType,
  backend,
}) => {

  const taskCreatedEvents: Array<Pick<TaskCreatedMessage, "tid" | "relation_type">> = [];
  const taskUpdatedEvents: Array<Pick<TaskCatalogRow, "tid" | "alive">> = [];
  const returnFocusSources = new Set<number>();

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
        } else if (data.type === "focus_hint" && data.to_tid === 1) {
          returnFocusSources.add(data.from_tid);
        }
      } catch {
        /* ignore non-JSON frames */
      }
    });
  });

  // 1. Enter a conversation session and create a spike subtask.
  await enterSession(page);
  await sendMessage(page, "call task spike worktree-archive-test");

  // 2. Wait for spike to be created.
  await expect(async () => {
    const spike = taskCreatedEvents.find((e) => e.relation_type === "subtask");
    expect(spike).toBeTruthy();
  }).toPass();
  const spikeTid = taskCreatedEvents.find(
    (e) => e.relation_type === "subtask",
  )!.tid;

  // 3. Wait for spike to complete (alive: true → alive: false).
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

  // 4. Wait for batch settlement to return focus to the parent.
  await expect.poll(() => returnFocusSources.has(spikeTid)).toBe(true);
  await expect(page.locator('.sidebar-item[data-tid="1"].active')).toBeVisible();

  // 5. Navigate to the spike task and wait for the Archive button (task is inactive).
  await expect(async () => {
    await page.locator(`.sidebar-item[data-tid="${spikeTid}"]`).click();
    await expect(
      page.locator(`.sidebar-item[data-tid="${spikeTid}"].active`),
    ).toBeVisible();
    await expect(page.locator(".btn-banner-archive")).toBeVisible();
    await expect(page.locator(".btn-banner-archive")).toHaveAttribute(
      "aria-label",
      "Archive",
    );
  }).toPass();

  // Verify worktree directory exists before archiving.
  const wtDir = `${taskDirPath(spikeTid)}/worktree`;
  expect(existsSync(wtDir)).toBe(true);
  const branchRef = `refs/heads/cydo/${spikeTid}`;
  expect(
    execFileSync("git", ["-C", wtDir, "symbolic-ref", "HEAD"], {
      encoding: "utf8",
    }).trim(),
  ).toBe(branchRef);

  // 6. Archive the spike task.
  await page.locator(".btn-banner-archive").click();
  await expect(page.locator(".btn-banner-archive")).toHaveAttribute(
    "aria-label",
    "Unarchive",
    {
      timeout: responseTimeout(agentType),
    },
  );

  // Verify worktree directory is removed and archive ref exists.
  expect(existsSync(wtDir)).toBe(false);
  let archiveRefExists = false;
  try {
    execSync(
      `git -C ${backend.wsDir} rev-parse refs/cydo/worktree-archive/${spikeTid}`,
      { stdio: "ignore" },
    );
    archiveRefExists = true;
  } catch {
    /* ref does not exist */
  }
  expect(archiveRefExists).toBe(true);
  expect(
    spawnSync("git", [
      "-C",
      backend.wsDir,
      "rev-parse",
      "--verify",
      "--quiet",
      branchRef,
    ]).status,
  ).toBe(1);

  // 7. Unarchive the spike task.
  await page.locator(".btn-banner-archive").click();
  await expect(page.locator(".btn-banner-archive")).toHaveAttribute(
    "aria-label",
    "Archive",
    {
      timeout: responseTimeout(agentType),
    },
  );

  // Verify worktree directory is restored.
  expect(existsSync(wtDir)).toBe(true);
  expect(
    execFileSync("git", ["-C", wtDir, "symbolic-ref", "HEAD"], {
      encoding: "utf8",
    }).trim(),
  ).toBe(branchRef);
});
