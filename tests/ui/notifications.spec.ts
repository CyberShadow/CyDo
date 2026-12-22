import { randomUUID } from "node:crypto";
import { rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import {
  currentTaskTid,
  enterSession,
  expect,
  responseTimeout,
  sendMessage,
  test,
  type Page,
} from "./fixtures";

// Chromium headless shell reports every tab as focused.
test.use({ channel: "chromium", serviceWorkers: "allow" });

test("shows a task notification when both CyDo tabs are in the background", async ({
  page,
  context,
  backend,
  agentType,
}) => {
  const timeout = responseTimeout(agentType);
  const releasePath = join(backend.wsDir, `end-hold-${randomUUID()}`);
  const disableFocusEmulation = async (target: Page) => {
    const session = await context.newCDPSession(target);
    await session.send("Emulation.setFocusEmulationEnabled", {
      enabled: false,
    });
  };

  await context.grantPermissions(["notifications"]);
  await disableFocusEmulation(page);
  await enterSession(page);
  await expect
    .poll(() =>
      page.evaluate(
        async () =>
          (await navigator.serviceWorker.getRegistration("/_/assets/"))?.active
            ?.state,
      ),
    )
    .toBe("activated");

  try {
    await sendMessage(
      page,
      `run command until test -f '${releasePath}'; do sleep 0.1; done && echo end-hold-done`,
    );
    await expect(page.locator(".tool-call").first()).toBeVisible({ timeout });
    const tid = currentTaskTid(page);
    const taskTitle = "Test Task";
    await expect(page.locator(".task-bar-title:visible")).toHaveText(taskTitle);

    await page.goto("/");
    const second = await context.newPage();
    await disableFocusEmulation(second);
    await second.goto("/");
    const background = await context.newPage();
    await disableFocusEmulation(background);

    const nextFocus = (target: Page) =>
      target.evaluateHandle(() => {
        const observed = { focused: false };
        window.addEventListener(
          "focus",
          () => {
            observed.focused = true;
          },
          { once: true },
        );
        return observed;
      });
    const firstFocus = await nextFocus(page);
    await page.bringToFront();
    await page.waitForFunction(() => document.hasFocus());
    const secondFocus = await nextFocus(second);
    await second.bringToFront();
    await second.waitForFunction(() => document.hasFocus());
    await background.bringToFront();
    await background.waitForFunction(() => document.hasFocus());
    expect(await page.evaluate(() => document.hasFocus())).toBe(false);
    expect(await second.evaluate(() => document.hasFocus())).toBe(false);

    expect(
      await firstFocus.evaluate(({ focused }) => focused),
      "first CyDo tab received a focus event",
    ).toBe(true);
    expect(
      await secondFocus.evaluate(({ focused }) => focused),
      "second CyDo tab received a focus event",
    ).toBe(true);

    writeFileSync(releasePath, "");
    const tag = `cydo-${tid}`;
    await expect
      .poll(
        () =>
          page.evaluate(async (tag) => {
            const registration =
              await navigator.serviceWorker.getRegistration("/_/assets/");
            const notifications = await registration?.getNotifications({ tag });
            return notifications?.map(({ tag, title, data }) => ({
              tag,
              title,
              data,
            }));
          }, tag),
        { timeout },
      )
      .toEqual([
        {
          tag,
          title: taskTitle,
          data: {
            tid,
            project: { workspace: "local", name: "cydo-test-workspace" },
          },
        },
      ]);

    for (const tab of [page, second]) {
      expect(
        await tab.evaluate(() => navigator.serviceWorker.controller),
      ).toBeNull();
    }
  } finally {
    rmSync(releasePath, { force: true });
  }
});
