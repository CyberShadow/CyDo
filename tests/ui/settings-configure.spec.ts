import { readFileSync, writeFileSync } from "node:fs";
import type { ControlMessage, TaskCatalogRow } from "../../web/src/protocol";
import { serverEndpoints } from "../../web/src/serverEndpoints";
import { withTestAgentEnvironment } from "../lib/config";
import {
  assistantText,
  expect,
  sendMessage,
  test,
  type Locator,
} from "./fixtures";

test("Settings explains how to enable the configuration editor", async ({
  page,
}) => {
  await page.goto("/");
  await page.getByRole("button", { name: "Settings", exact: true }).click();

  const dialog = page.getByRole("dialog", { name: "Settings" });
  await expect(
    dialog.getByText("ui.config_editor: true", { exact: true }),
  ).toBeVisible();
  await expect(dialog.getByText("cydo init", { exact: true })).toBeVisible();
  await expect(dialog.getByRole("button")).toHaveCount(1);
  await expect(dialog.getByRole("button")).toHaveAccessibleName("Close");
  await expect(page).toHaveURL("/");
});

test.describe("with the configuration editor enabled", () => {
  const marker = "# Settings browser fixture for task-types.yaml";
  test.use({
    cydoConfig: async ({ agentType }, use) => {
      writeFileSync(
        "/tmp/playwright-home/.config/cydo/task-types.yaml",
        `${marker}\ntask_types: {}\n`,
      );
      await use(`default_agent: ${agentType}
workspaces: {}
ui: {config_editor: true, sidebar: {order: oldest_first}}
`);
    },
  });

  test("Settings reads both files and reuses its configure draft on home", async ({
    page,
  }) => {
    const tasks = new Map<number, TaskCatalogRow>();
    const fileRequestTaskIds = new Set<string | null>();
    let catalogComplete = false;
    function receiveTask(task: TaskCatalogRow) {
      tasks.set(task.tid, task);
    }
    type Delta = Extract<
      ControlMessage,
      { type: "task_updated" | "task_deleted" }
    >;
    function applyDelta(frame: Delta) {
      if (frame.type === "task_updated") receiveTask(frame.task);
      else tasks.delete(frame.tid);
    }
    page.on("websocket", (socket) => {
      if (new URL(socket.url()).pathname !== "/_/ws") return;
      // Deltas ahead of the socket's first catalog reply, which a list keeps.
      const early: Delta[] = [];
      let replied = false;
      let listing = false;
      socket.on("framereceived", ({ payload }) => {
        const frame = JSON.parse(payload.toString()) as ControlMessage;
        if (frame.type === "tasks_list") {
          // A full list replaces the rows collected before it.
          if (!listing) {
            tasks.clear();
            early.splice(0).forEach(applyDelta);
          }
          listing = !frame.complete;
          replied = true;
          frame.tasks.forEach(receiveTask);
          catalogComplete = frame.complete;
        }
        // A reload resumes from the cache: changes to the catalog seen so far.
        if (frame.type === "tasks_resume") {
          replied = true;
          frame.tasks.forEach(receiveTask);
          for (const tid of frame.deleted) tasks.delete(tid);
          catalogComplete = true;
        }
        if (frame.type === "task_updated" || frame.type === "task_deleted") {
          if (!replied) early.push(frame);
          applyDelta(frame);
        }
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
    await expect(viewer).toContainText("config_editor");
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

  test("Settings saves a manual edit and shows the invalid-config notice", async ({
    page,
  }) => {
    await page.goto("/");
    await page.getByRole("button", { name: "Settings", exact: true }).click();

    const dialog = page.getByRole("dialog", { name: "Settings" });
    const viewer = dialog.locator("pre");
    const pencil = dialog.getByRole("button", {
      name: "Edit configuration file",
    });
    const editor = dialog.getByRole("textbox", { name: "Edit config.yaml" });
    const save = dialog.getByRole("button", { name: "Save", exact: true });
    const configPath = "/tmp/playwright-home/.config/cydo/config.yaml";

    await expect(viewer).toContainText("order: oldest_first");
    await pencil.click();
    const edited = (await editor.inputValue()).replace(
      "order: oldest_first",
      "order: newest_first",
    );
    await editor.fill(edited);
    await save.click();
    await expect(viewer).toContainText("order: newest_first");
    expect(readFileSync(configPath, "utf8")).toBe(edited);

    await pencil.click();
    await editor.fill("ui: [\n");
    await save.click();
    await expect(dialog.locator(".notice-bar")).toContainText(
      "config.yaml was not reloaded",
    );
  });

  test("Settings sends a wrapped request and continues with the task's shared draft", async ({
    page,
  }) => {
    await page.goto("/");
    const open = page.getByRole("button", { name: "Settings", exact: true });
    const dialog = page.getByRole("dialog", { name: "Settings" });
    const dialogInput = dialog.locator(".input-textarea");
    const taskInput = page.locator(".input-textarea:visible");
    const first = 'reply with "configuration reviewed"';
    const second = 'reply with "configuration summarized"';

    await open.click();
    await sendMessage(dialog, first);
    await expect(dialog).toHaveCount(0);
    await expect(page).toHaveURL(/\/task\/\d+$/);
    const message = page.locator(".user-message:visible", { hasText: first });
    await expect(message).toContainText(
      "The user's configuration request follows.",
    );
    await expect(assistantText(page, /^configuration reviewed$/)).toBeVisible();
    const taskUrl = page.url();

    await taskInput.fill("keep");
    await page.locator(".sidebar-back-btn:visible").click();
    await expect(page).toHaveURL("/");
    await open.click();
    await expect(dialogInput).toHaveValue("keep");

    await sendMessage(dialog, second);
    await expect(dialog).toHaveCount(0);
    await expect(page).toHaveURL(taskUrl);
    await expect(message).toBeVisible();
    await expect(
      page.locator(".user-message:visible", { hasText: second }),
    ).toHaveText(second);
    await expect(
      assistantText(page, /^configuration summarized$/),
    ).toBeVisible();
  });

  test.describe("with short and long configuration files", () => {
    const shortFile = `${marker}\ntask_types: {}\n# End of short file\n`;
    const configEnd = "# End of long file";
    test.use({
      viewport: { width: 1440, height: 900 },
      cydoConfig: async ({ agentType }, use) => {
        writeFileSync(
          "/tmp/playwright-home/.config/cydo/task-types.yaml",
          shortFile,
        );
        const config = `default_agent: ${agentType}
workspaces: {}
ui: {config_editor: true}
`;
        const lines = withTestAgentEnvironment(config).trimEnd().split("\n");
        await use(
          config + "# Padding\n".repeat(199 - lines.length) + configEnd,
        );
      },
    });

    test("Settings keeps its height across files and edit modes", async ({
      page,
    }) => {
      await page.goto("/");
      await page.getByRole("button", { name: "Settings", exact: true }).click();

      const dialog = page.getByRole("dialog", { name: "Settings" });
      const viewer = dialog.locator("pre");
      const pencil = dialog.getByRole("button", {
        name: "Edit configuration file",
      });

      async function textOrigin(surface: Locator) {
        return surface.evaluate((element) => {
          const { x, y } = element.getBoundingClientRect();
          const style = getComputedStyle(element);
          return {
            x:
              x +
              parseFloat(style.borderLeftWidth) +
              parseFloat(style.paddingLeft),
            y:
              y +
              parseFloat(style.borderTopWidth) +
              parseFloat(style.paddingTop),
          };
        });
      }

      await expect(viewer).toContainText(configEnd);
      const dialogHeight = (await dialog.boundingBox())!.height;
      const viewBox = (await viewer.boundingBox())!;
      const viewText = await textOrigin(viewer);

      await dialog
        .getByRole("button", { name: "task-types.yaml", exact: true })
        .click();
      await expect(viewer).toContainText(marker);
      expect(
        (await dialog.boundingBox())!.height,
        "short file in view mode",
      ).toBe(dialogHeight);
      expect(await viewer.boundingBox()).toEqual(viewBox);

      await pencil.click();
      const shortEditor = dialog.getByRole("textbox", {
        name: "Edit task-types.yaml",
      });
      await expect(shortEditor).toHaveValue(shortFile);
      const editBox = (await shortEditor.boundingBox())!;
      expect(
        (await dialog.boundingBox())!.height,
        "short file in edit mode",
      ).toBe(dialogHeight);
      expect(editBox.height).toBeGreaterThan(viewBox.height);
      expect(await textOrigin(shortEditor)).toEqual(viewText);

      await dialog.getByRole("button", { name: "Cancel", exact: true }).click();
      await dialog
        .getByRole("button", { name: "config.yaml", exact: true })
        .click();
      await expect(viewer).toContainText(configEnd);
      await pencil.click();
      const longEditor = dialog.getByRole("textbox", {
        name: "Edit config.yaml",
      });
      await expect(longEditor).toHaveValue(new RegExp(configEnd));
      expect(
        (await dialog.boundingBox())!.height,
        "long file in edit mode",
      ).toBe(dialogHeight);
      expect(await longEditor.boundingBox()).toEqual(editBox);
    });
  });
});
