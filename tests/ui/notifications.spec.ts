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

test("opens a background task notification in the last focused CyDo tab", async ({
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

    const taskPath = `/local/cydo-test-workspace/task/${tid}`;
    // Query markers identify the two welcome tabs in the browser's client list.
    await page.goto("/?notification-tab=first");
    const second = await context.newPage();
    await disableFocusEmulation(second);
    await second.goto("/?notification-tab=second");
    const background = await context.newPage();
    await disableFocusEmulation(background);

    const scriptURL = await page.evaluate(
      async () =>
        (await navigator.serviceWorker.getRegistration("/_/assets/"))?.active
          ?.scriptURL,
    );
    const worker = context
      .serviceWorkers()
      .find((worker) => worker.url() === scriptURL);
    if (!worker) throw new Error("Notification Service Worker is missing");

    const browserOrder = () =>
      worker.evaluate(async () => {
        const { clients } = self as unknown as {
          clients: {
            matchAll(options: {
              type: "window";
              includeUncontrolled: true;
            }): Promise<{ url: string }[]>;
          };
        };
        return (
          await clients.matchAll({ type: "window", includeUncontrolled: true })
        )
          .map(({ url }) => new URL(url).searchParams.get("notification-tab"))
          .filter((marker) => marker !== null);
      });
    const firstInList = (await browserOrder())[0];
    const tabA = firstInList === "first" ? page : second;
    const tabB = firstInList === "first" ? second : page;
    const urlA = tabA.url();
    const markerB = new URL(tabB.url()).searchParams.get("notification-tab");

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
    const firstFocus = await nextFocus(tabA);
    await tabA.bringToFront();
    await tabA.waitForFunction(() => document.hasFocus());
    const secondFocus = await nextFocus(tabB);
    await tabB.bringToFront();
    await tabB.waitForFunction(() => document.hasFocus());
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

    // Rule 3 must use the recorded focus order to select B over A.
    expect(await browserOrder()).toEqual([firstInList, markerB]);
    await worker.evaluate(async (tag) => {
      const { registration } = self as unknown as {
        registration: ServiceWorkerRegistration;
      };
      const [notification] = await registration.getNotifications({ tag });
      if (!notification) throw new Error(`Missing notification ${tag}`);
      // A synthetic click cannot grant the window interaction required by
      // WindowClient.focus(). Join the work and allow that browser refusal.
      const pending: Promise<unknown>[] = [];
      self.dispatchEvent(
        Object.assign(new Event("notificationclick"), {
          notification,
          waitUntil: (work: Promise<unknown>) => pending.push(work),
        }),
      );
      if (pending.length !== 1)
        throw new Error("Notification click did not extend the worker event");
      try {
        await Promise.all(pending);
      } catch (error) {
        if (
          !(
            error instanceof DOMException && error.name === "InvalidAccessError"
          )
        )
          throw error;
      }
    }, tag);

    await expect(tabB).toHaveURL(taskPath);
    await expect(tabA).toHaveURL(urlA);
    await expect
      .poll(() =>
        page.evaluate(async (tag) => {
          const registration =
            await navigator.serviceWorker.getRegistration("/_/assets/");
          return (await registration?.getNotifications({ tag }))?.length;
        }, tag),
      )
      .toBe(0);
  } finally {
    rmSync(releasePath, { force: true });
  }
});
