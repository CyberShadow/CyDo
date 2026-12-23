import { usageHistoryProvider } from "../lib/plan-usage";
import {
  assistantText,
  enterSession,
  expect,
  flushRendering,
  responseTimeout,
  sendMessage,
  test as base,
} from "./fixtures";

const test = base.extend({
  backendEnv: async ({ agentType }, use) => {
    await use(usageHistoryProvider(agentType).backendEnv);
  },
});

test("opens usage history and restores focus on Escape", async ({
  page,
  agentType,
  backend,
}) => {
  const provider = usageHistoryProvider(agentType);
  provider.prepareProfile(backend.env);
  await provider.setUtilization(42);

  await enterSession(page);
  await sendMessage(page, 'Please reply with "usage history ready"');
  const timeout = responseTimeout(agentType);
  await expect(assistantText(page, /^usage history ready$/)).toBeVisible({
    timeout,
  });

  const banner = page.getByRole("button", {
    name: "Open usage history",
    exact: true,
  });
  await expect(banner).toBeVisible({ timeout });
  await expect(banner).toContainText("42%");
  await page.locator(".input-textarea:visible").first().focus();
  // Exercise browsers that do not focus a button when it is clicked.
  await banner.evaluate((button) => {
    button.addEventListener("mousedown", (event) => event.preventDefault(), {
      once: true,
    });
  });
  await banner.click();

  const dialog = page.getByRole("dialog", {
    name: "Usage history",
    exact: true,
  });
  await expect(dialog).toBeVisible();
  for (const name of [
    "Plan utilization",
    "Projected usage at reset",
    "Token usage",
  ]) {
    const section = dialog.locator("section").filter({
      has: page.getByRole("heading", { name, exact: true }),
    });
    const canvas = section
      .getByRole("img", { name, exact: true })
      .locator("canvas");
    if (name === "Plan utilization") {
      await expect(canvas).toBeVisible();
    } else {
      const empty = section.getByText("No data in this range.", {
        exact: true,
      });
      await expect(canvas.or(empty)).toBeVisible();
    }
  }

  const capacityTitle = "Work per 1% of plan used";
  const capacity = dialog.locator("section").filter({
    has: page.getByRole("heading", { name: capacityTitle, exact: true }),
  });
  await expect(
    capacity.getByRole("combobox", { name: "Plan limit", exact: true }),
  ).toBeVisible();
  const capacityCanvas = capacity
    .getByRole("img", { name: capacityTitle, exact: true })
    .locator("canvas");
  const notEnough = capacity.getByText("Not enough data for a level yet", {
    exact: true,
  });
  await expect(capacityCanvas.or(notEnough).first()).toBeVisible({ timeout });

  const planChart = dialog
    .getByRole("img", { name: "Plan utilization", exact: true })
    .locator("canvas");
  const originalCanvas = await planChart.elementHandle();
  const grouping = dialog.getByRole("combobox", { name: "Group tokens by" });
  await grouping.selectOption("kind");
  await expect(grouping).toHaveValue("kind");
  await flushRendering(page);
  expect.soft(
    await planChart.evaluate(
      (canvas, original) => canvas === original,
      originalCanvas,
    ),
    "Token grouping keeps the plan chart canvas",
  ).toBe(true);

  const canvasBeforeRefresh = await planChart.elementHandle();
  const peer = await page.context().newPage();
  const release = Promise.withResolvers<void>();
  const historyRequest = "**/_/api/usage-history?*";
  const refresh = Promise.withResolvers<void>();
  await page.route(historyRequest, async (route) => {
    const response = await route.fetch();
    refresh.resolve();
    await release.promise;
    await route.fulfill({ response });
  });
  try {
    await provider.setUtilization(67);
    await enterSession(peer);
    await sendMessage(peer, 'Please reply with "usage history refreshed"');
    await expect(assistantText(peer, /^usage history refreshed$/)).toBeVisible({
      timeout,
    });
    await refresh.promise;
    await peer.close();
    await flushRendering(page);
    expect.soft(
      await canvasBeforeRefresh.evaluate((canvas) => canvas.isConnected),
      "The original plan chart canvas stays attached during the live refresh",
    ).toBe(true);
    await expect(planChart).toBeVisible();
  } finally {
    release.resolve();
    await page.unrouteAll({ behavior: "wait" });
  }

  await dialog.getByText("View plan utilization data", { exact: true }).click();
  const planData = dialog.getByRole("table", { name: "Plan utilization" });
  await expect(
    planData.getByRole("cell", { name: "67 %", exact: true }).first(),
  ).toBeVisible({ timeout });

  const plot = dialog.getByRole("img", { name: "Plan utilization", exact: true });
  const overlay = plot.locator(".u-over");
  const tooltip = plot.locator(".usage-chart-tooltip");
  const hoverLiveSample = async () => {
    await expect(async () => {
      const bounds = await overlay.boundingBox();
      expect(bounds).not.toBeNull();
      await page.mouse.move(
        bounds!.x + bounds!.width - 1,
        bounds!.y + bounds!.height / 2,
      );
      await expect(tooltip).toBeVisible({ timeout: 500 });
    }).toPass();
  };

  await page.setViewportSize({ width: 1280, height: 720 });
  await hoverLiveSample();
  await test.step("widening while the pointer is over the plot clears the tooltip", async () => {
    await page.setViewportSize({ width: 1400, height: 720 });
    await flushRendering(page);
    expect.soft(await tooltip.isVisible()).toBe(false);
  });

  await hoverLiveSample();
  await test.step("wheel scrolling the modal clears the tooltip", async () => {
    const panel = dialog.locator(".usage-history");
    const before = await panel.evaluate((element) => element.scrollTop);
    await page.mouse.wheel(0, 20);
    await expect
      .poll(() => panel.evaluate((element) => element.scrollTop))
      .toBeGreaterThan(before);
    await flushRendering(page);
    expect.soft(await tooltip.isVisible()).toBe(false);
  });

  await page.keyboard.press("Escape");
  await expect(dialog).toBeHidden();
  await expect(banner).toBeFocused();
});
