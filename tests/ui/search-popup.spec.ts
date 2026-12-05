import {
  enterSession,
  expect,
  responseTimeout,
  sendMessage,
  test,
} from "./fixtures";

test("search keeps Tab and Escape inside the popup above Task details", async ({
  page,
  agentType,
}) => {
  const title = "Search focus regression";
  await enterSession(page);
  await sendMessage(page, `Please reply with "${title}"`);
  await expect(page.locator(".task-bar-title:visible")).toHaveText(title, {
    timeout: responseTimeout(agentType),
  });

  const details = page.getByRole("button", {
    name: "Task details",
    exact: true,
  });
  const panel = page.locator(".task-panel");
  await details.click();
  await expect(panel).toBeVisible();
  await expect(details).toBeFocused();

  await page.keyboard.press("Control+k");
  const popup = page.locator(".search-popup");
  const input = popup.locator(".search-input");
  await expect(input).toBeFocused();

  const footer = popup.locator(".search-footer");
  const clickFooterPadding = () => footer.click({ position: { x: 4, y: 4 } });
  await clickFooterPadding();
  await expect(panel).toBeVisible();
  const dialog = page.getByRole("dialog", { name: "Search sessions" });
  await expect(dialog).toBeFocused();

  const controls = await dialog
    .locator("input:enabled, button:enabled, a[href]")
    .count();
  const lastScope = dialog.getByRole("button", { name: "Global", exact: true });
  for (const [start, key] of [
    [lastScope, "Tab"],
    [input, "Shift+Tab"],
  ] as const) {
    await start.focus();
    await expect(start).toBeFocused();
    let movedWithinDialog = false;
    for (let i = 0; i < controls + 2; i++) {
      await page.keyboard.press(key);
      const focus = await start.evaluate((initialControl) => {
        const dialog = initialControl.closest("dialog")!;
        const active = document.activeElement;
        return {
          contained:
            dialog.contains(active) ||
            (active === document.body && !document.hasFocus()),
          movedToControl:
            active !== initialControl &&
            active !== dialog &&
            dialog.contains(active),
        };
      });
      expect(
        focus.contained,
        `${key} press ${i + 1} keeps focus away from the task page`,
      ).toBe(true);
      movedWithinDialog ||= focus.movedToControl;
    }
    expect(movedWithinDialog, `${key} moves focus within search`).toBe(true);
  }

  await clickFooterPadding();
  await expect(dialog).toBeFocused();
  await page.keyboard.press("Escape");
  await expect(dialog).toHaveCount(0);
  await expect(panel).toBeVisible();
  await expect(details).toBeFocused();

  await page.keyboard.press("Escape");
  await expect(panel).toBeHidden();
});
