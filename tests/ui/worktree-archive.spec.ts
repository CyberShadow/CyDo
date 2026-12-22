import type {
  TaskCreatedMessage,
  TaskCatalogRow,
} from "../../web/src/protocol";
import { existsSync } from "fs";
import { taskDirPath } from "../lib/backend";
import {
  waitForTaskAlive,
  test,
  expect,
  enterSession,
  sendMessage,
  responseTimeout,
  taskPane,
  killTask,
} from "./fixtures";

test("cannot archive parent with alive descendant", async ({ page }) => {
  const taskCreatedEvents: Array<
    Pick<TaskCreatedMessage, "tid" | "relation_type">
  > = [];
  const taskUpdatedEvents: TaskCatalogRow[] = [];
  const archiveRequests: number[] = [];

  page.on("websocket", (ws) => {
    ws.on("framesent", (event) => {
      const data = JSON.parse(event.payload.toString());
      if (data.type === "set_archived") archiveRequests.push(data.tid);
    });
    ws.on("framereceived", (event) => {
      try {
        const data = JSON.parse(event.payload.toString());
        if (data.type === "task_created") {
          taskCreatedEvents.push({
            tid: data.tid,
            relation_type: data.relation_type,
          });
        } else if (
          data.type === "task_updated" ||
          data.type === "task_catalog_updated"
        ) {
          taskUpdatedEvents.push(data.task);
        }
      } catch {
        /* ignore non-JSON frames */
      }
    });
  });

  // 1. Enter a conversation session and create a spike that stalls.
  await enterSession(page);
  await sendMessage(page, "call task spike stall session");

  // 2. Wait for the conversation task_created event (first event).
  await expect(async () => {
    expect(taskCreatedEvents.length).toBeGreaterThan(0);
  }).toPass();
  const convTid = taskCreatedEvents[0].tid;

  // 3. Wait for spike to be created and alive.
  await expect(async () => {
    const spike = taskCreatedEvents.find((e) => e.relation_type === "subtask");
    expect(spike).toBeTruthy();
  }).toPass();
  const spikeTid = taskCreatedEvents.find(
    (e) => e.relation_type === "subtask",
  )!.tid;

  await expect(async () => {
    const aliveEvent = taskUpdatedEvents.find(
      (e) => e.tid === spikeTid && e.alive,
    );
    expect(aliveEvent).toBeTruthy();
  }).toPass();

  // 4. Navigate to the parent conversation task (which is alive, waiting for
  //    the stalling spike's MCP result).
  await expect(async () => {
    await page.locator(`.sidebar-item[data-tid="${convTid}"]`).click();
    await expect(
      page.locator(`.sidebar-item[data-tid="${convTid}"].active`),
    ).toBeVisible();
  }).toPass();

  const latestParentUpdate = () =>
    taskUpdatedEvents.findLast((event) => event.tid === convTid);
  await expect
    .poll(() => latestParentUpdate()?.action_refusals?.archive)
    .toMatch(/^Cannot archive: task \d+ is still running$/);
  await page.keyboard.press("Control+Shift+A");
  expect(archiveRequests).not.toContain(convTid);
  expect(latestParentUpdate()?.archived ?? false).toBe(false);

  await page.locator(`.sidebar-item[data-tid="${spikeTid}"]`).click();
  await expect(page).toHaveURL(new RegExp(`/task/${spikeTid}$`));
  const spikePane = taskPane(page, spikeTid);
  await killTask(spikePane);
  await expect(page).toHaveURL(new RegExp(`/task/${convTid}$`));
  await page.locator(`.sidebar-item[data-tid="${spikeTid}"]`).click();
  await waitForTaskAlive(page, false, spikeTid);
});

test("archiving parent task archives spike's worktree", async ({
  page,
  agentType,
}) => {
  const taskCreatedEvents: Array<
    Pick<TaskCreatedMessage, "tid" | "relation_type">
  > = [];
  const taskUpdatedEvents: Array<Pick<TaskCatalogRow, "tid" | "alive">> = [];

  page.on("websocket", (ws) => {
    ws.on("framereceived", (event) => {
      try {
        const data = JSON.parse(event.payload.toString());
        if (data.type === "task_created") {
          taskCreatedEvents.push({
            tid: data.tid,
            relation_type: data.relation_type,
          });
        } else if (
          data.type === "task_updated" ||
          data.type === "task_catalog_updated"
        ) {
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

  // 1. Enter a conversation session and create a spike subtask.
  await enterSession(page);
  await sendMessage(page, "call task spike worktree-archive-test");

  // 2. Wait for the conversation task_created event (first event).
  await expect(async () => {
    expect(taskCreatedEvents.length).toBeGreaterThan(0);
  }).toPass();
  const convTid = taskCreatedEvents[0].tid;

  // 3. Wait for spike to be created.
  await expect(async () => {
    const spike = taskCreatedEvents.find((e) => e.relation_type === "subtask");
    expect(spike).toBeTruthy();
  }).toPass();
  const spikeTid = taskCreatedEvents.find(
    (e) => e.relation_type === "subtask",
  )!.tid;

  // 4. Wait for spike to complete (alive: true → alive: false).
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

  // 5. Wait for auto-navigation away from the spike.
  await page.waitForURL((url) => !url.pathname.endsWith(`/task/${spikeTid}`));

  // 6. Navigate to the parent conversation task.
  await expect(async () => {
    await page.locator(`.sidebar-item[data-tid="${convTid}"]`).click();
    await expect(
      page.locator(`.sidebar-item[data-tid="${convTid}"].active`),
    ).toBeVisible();
  }).toPass();

  // 7. Stop the parent if it is still alive.
  if (taskUpdatedEvents.findLast((event) => event.tid === convTid)?.alive)
    await killTask(taskPane(page, convTid));
  await waitForTaskAlive(page, false, convTid);

  // Verify spike's worktree exists before archiving parent.
  const wtDir = `${taskDirPath(spikeTid)}/worktree`;
  expect(existsSync(wtDir)).toBe(true);

  // 8. Archive the parent conversation task.
  await page.locator(".btn-banner-archive:visible").click();
  await expect(page.locator(".btn-banner-archive:visible")).toHaveAttribute(
    "aria-label",
    "Unarchive",
    { timeout: responseTimeout(agentType) },
  );

  // Spike's worktree should be removed (parent cascade archived it).
  expect(existsSync(wtDir)).toBe(false);

  // 9. Unarchive the parent conversation task.
  await page.locator(".btn-banner-archive:visible").click();
  await expect(page.locator(".btn-banner-archive:visible")).toHaveAttribute(
    "aria-label",
    "Archive",
    { timeout: responseTimeout(agentType) },
  );

  // Spike's worktree should be restored.
  expect(existsSync(wtDir)).toBe(true);
});
