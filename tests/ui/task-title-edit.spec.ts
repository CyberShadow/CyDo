import type { Page } from "@playwright/test";
import {
  enterSession,
  expect,
  responseTimeout,
  sendMessage,
  test,
} from "./fixtures";

async function expectTaskTitle(page: Page, title: string) {
  await expect(page.locator(".task-bar-title:visible")).toHaveText(title);
  await expect(page.locator(".sidebar-item.active .sidebar-label")).toHaveText(
    title,
  );
}

test(
  "edited task title syncs across tabs and survives a backend restart",
  async ({ page, context, backend, agentType }) => {
    const generated = "Generated planning title";
    const edited = "Reviewed planning title";
    await enterSession(page);
    await sendMessage(page, `Please reply with "${generated}"`);
    await expect(page.locator(".task-bar-title:visible")).toHaveText(
      generated,
      {
        timeout: responseTimeout(agentType),
      },
    );

    const taskUrl = page.url();
    const secondTab = await context.newPage();
    await secondTab.goto(taskUrl);
    await expectTaskTitle(secondTab, generated);

    const titleEditor = page.locator("form.task-panel-title");
    const input = page.getByRole("textbox", { name: "Title", exact: true });
    const editButton = page.getByRole("button", {
      name: "Edit title",
      exact: true,
    });
    await page
      .getByRole("button", { name: "Task details", exact: true })
      .click();
    await expect(input).toBeHidden();
    await editButton.click();
    await expect(input).toBeFocused();
    await input.press("Escape");
    await expect(input).toBeHidden();

    await page
      .getByRole("button", { name: `Edit title: ${generated}` })
      .click();
    await expect(input).toBeFocused();
    await input.fill("");
    await input.press("Enter");
    const error = page.locator(".command-error-dialog");
    await expect(error).toContainText(
      "Title cannot be empty after a task has started",
    );
    await error.getByRole("button", { name: "Dismiss" }).click();
    await expect(input).toHaveValue("");
    await input.fill(edited);
    await titleEditor.getByRole("button", { name: "Save", exact: true }).click();

    await expect(input).toBeHidden();
    await expect(editButton).toBeVisible();
    await expectTaskTitle(page, edited);
    await expectTaskTitle(secondTab, edited);

    await backend.restart();
    await page.reload();
    await expectTaskTitle(page, edited);
  },
);

test(
  "a held title save receipt leaves a reopened editor open",
  async ({ page, context, agentType }) => {
    const generated = "Generated planning title";
    const edited = "Same value in a different edit";
    let titleWrites = 0;
    let titleWriteId: string | undefined;
    let release: (() => void) | undefined;
    await page.routeWebSocket((url) => url.pathname === "/_/ws", (browserSocket) => {
      const serverSocket = browserSocket.connectToServer();
      browserSocket.onMessage((frame) => {
        const message = JSON.parse(frame.toString());
        if (message.type === "set_task_title") {
          titleWrites++;
          titleWriteId ??= message.correlation_id;
        }
        serverSocket.send(frame);
      });
      serverSocket.onMessage((frame) => {
        const message = JSON.parse(frame.toString());
        if (
          message.type === "task_write_result" &&
          message.correlation_id === titleWriteId
        ) {
          release = () => browserSocket.send(frame);
        } else {
          browserSocket.send(frame);
        }
      });
    });
    await enterSession(page);
    await sendMessage(page, `Please reply with "${generated}"`);
    await expect(page.locator(".task-bar-title:visible")).toHaveText(
      generated,
      {
        timeout: responseTimeout(agentType),
      },
    );

    const titleEditor = page.locator("form.task-panel-title");
    const input = page.getByRole("textbox", { name: "Title", exact: true });
    await page
      .getByRole("button", { name: `Edit title: ${generated}` })
      .click();
    await input.fill(edited);
    await titleEditor.getByRole("button", { name: "Save", exact: true }).click();
    await expect.poll(() => release !== undefined).toBe(true);
    await expectTaskTitle(page, edited);
    await input.press("Enter");
    await page.getByRole("button", { name: "Cancel", exact: true }).click();
    await page.getByRole("button", { name: "Edit title", exact: true }).click();
    await expect(input).toHaveValue(edited);

    await input.fill("Second save while the first receipt is held");
    const save = titleEditor.getByRole("button", { name: /^(Save|Saving…)$/ });
    await expect(save).toHaveText("Saving…");
    await expect(save).toBeDisabled();
    await input.press("Enter");
    // A later broadcast on the same socket proves the old receipt was delivered.
    const peer = await context.newPage();
    await peer.goto(page.url());
    await expectTaskTitle(peer, edited);

    release!();
    const peerTitle = "Changed in another tab";
    await peer.getByRole("button", { name: `Edit title: ${edited}` }).click();
    await peer
      .getByRole("textbox", { name: "Title", exact: true })
      .fill(peerTitle);
    await peer
      .locator("form.task-panel-title")
      .getByRole("button", { name: "Save", exact: true })
      .click();
    await expectTaskTitle(page, peerTitle);
    await expect(input).toBeVisible();
    await expect(save).toBeEnabled();
    expect(titleWrites, "one transmission for an unchanged pending Save").toBe(
      1,
    );
  },
);
