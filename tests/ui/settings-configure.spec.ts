import { writeFileSync } from "node:fs";
import type { ControlMessage, TaskListEntry } from "../../web/src/protocol";
import { serverEndpoints } from "../../web/src/serverEndpoints";
import { expect, test } from "./fixtures";

test("Settings explains how to enable agentic configuration", async ({
  page,
}) => {
  await page.goto("/");
  await page.getByRole("button", { name: "Settings", exact: true }).click();

  const dialog = page.getByRole("dialog", { name: "Settings" });
  await expect(
    dialog.getByText("ui.agentic_config: true", { exact: true }),
  ).toBeVisible();
  await expect(dialog.getByText("cydo init", { exact: true })).toBeVisible();
  await expect(dialog.getByRole("button")).toHaveCount(1);
  await expect(dialog.getByRole("button")).toHaveAccessibleName("Close");
  await expect(page).toHaveURL("/");
});

test.describe("with agentic configuration enabled", () => {
  const marker = "# Settings browser fixture for task-types.yaml";
  test.use({
    cydoConfig: async ({ agentType }, use) => {
      writeFileSync(
        "/tmp/playwright-home/.config/cydo/task-types.yaml",
        `${marker}\ntask_types: {}\n`,
      );
      await use(`default_agent: ${agentType}
workspaces: {}
ui: {agentic_config: true, sidebar: {order: oldest_first}}
`);
    },
  });

  test("Settings reads both files and reuses its configure draft on home", async ({
    page,
  }) => {
    const tasks = new Map<number, TaskListEntry>();
    const fileRequestTaskIds = new Set<string | null>();
    let catalogComplete = false;
    function receiveTask(task: TaskListEntry) {
      tasks.set(task.tid, task);
    }
    page.on("websocket", (socket) => {
      if (new URL(socket.url()).pathname !== "/_/ws") return;
      socket.on("framereceived", ({ payload }) => {
        const frame = JSON.parse(payload.toString()) as ControlMessage;
        if (frame.type === "tasks_list") {
          frame.tasks.forEach(receiveTask);
          catalogComplete = frame.complete;
        }
        if (frame.type === "task_updated") receiveTask(frame.task);
        if (frame.type === "task_deleted") tasks.delete(frame.tid);
      });
    });
    page.on("request", (request) => {
      const url = new URL(request.url());
      if (url.pathname === serverEndpoints.liveFile)
        fileRequestTaskIds.add(url.searchParams.get("tid"));
    });

    await page.goto("/");
    const open = page.getByRole("button", { name: "Settings", exact: true });
    const dialog = page.getByRole("dialog", { name: "Settings" });
    const viewer = dialog.locator("pre");
    await open.click();
    await expect(viewer).toContainText("agentic_config");
    await dialog
      .getByRole("button", { name: "task-types.yaml", exact: true })
      .click();
    await expect(viewer).toContainText(marker);
    await expect(page).toHaveURL("/");

    for (let cycle = 0; cycle < 3; cycle++) {
      await dialog.getByRole("button", { name: "Close", exact: true }).click();
      await expect(dialog).toHaveCount(0);
      await open.click();
      await expect(viewer).toContainText(marker);
      await expect(page).toHaveURL("/");
    }

    tasks.clear();
    catalogComplete = false;
    await page.reload();
    await expect.poll(() => catalogComplete).toBe(true);
    expect(fileRequestTaskIds.size).toBe(1);
    const [fileRequestTaskId] = fileRequestTaskIds;
    expect(
      [...tasks.values()]
        .filter(
          (task) =>
            task.workspace === "cydo-config" &&
            task.entry_point === "configure",
        )
        .map((task) => ({
          tid: String(task.tid),
          status: task.status,
          started: task.first_submission_accepted ?? false,
        })),
    ).toEqual([{ tid: fileRequestTaskId, status: "pending", started: false }]);
  });
});
