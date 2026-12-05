import {
  assistantText,
  enterSession,
  expect,
  expectTaskSettingsScroll,
  responseTimeout,
  sendMessage,
  taskDetailsToggle,
  test,
  type AgentType,
  type Locator,
  type Page,
} from "./fixtures";

async function openActions(page: Page, agentType: AgentType) {
  await enterSession(page);
  await sendMessage(page, 'Please reply with "task-panel-actions-ready"');
  await expect(assistantText(page, "task-panel-actions-ready")).toBeVisible({
    timeout: responseTimeout(agentType),
  });
  const panel = page.getByRole("region", { name: "Task details" });
  await taskDetailsToggle(page).click();
  const header = panel.locator(":scope > header");
  const compact = header.getByRole("button", { name: "Compact", exact: true });
  await expect(compact).toBeEnabled({ timeout: responseTimeout(agentType) });
  return { panel, header, compact };
}

async function expectAlignedButtons(header: Locator, actions: Locator[]) {
  const close = header.getByRole("button", { name: "Close task details" });
  await expect(close).toBeVisible();
  const reference = (await close.boundingBox())!;

  for (const button of [header.getByTitle("Copy task ID"), ...actions]) {
    await expect(button).toBeVisible();
    const box = (await button.boundingBox())!;
    expect(box.height).toBe(reference.height);
    expect(box.y + box.height / 2).toBe(reference.y + reference.height / 2);
  }
}

test.describe("desktop task details", () => {
  test.use({ viewport: { width: 1440, height: 900 } });

  test("compacts from the header and keeps Kill in the task bar", async ({
    page,
    agentType,
  }) => {
    const { panel, header, compact } = await openActions(page, agentType);
    await expect(
      panel.getByRole("button", { name: "Kill", exact: true }),
    ).toHaveCount(0);
    await expect(
      page.getByRole("button", { name: "Kill", exact: true }),
    ).toBeVisible();
    await expectAlignedButtons(header, [compact]);

    await compact.click();
    await expect(panel).toBeHidden();
    await expect(page.locator(".compact-boundary-message")).toBeVisible({
      timeout: responseTimeout(agentType),
    });
  });
});

test.describe("mobile task details", () => {
  test.use({
    viewport: { width: 390, height: 844 },
    isMobile: true,
    hasTouch: true,
  });

  test("aligns Compact with Kill and Archive in the header", async ({
    page,
    agentType,
  }) => {
    const { panel, header, compact } = await openActions(page, agentType);
    const kill = header.getByRole("button", { name: "Kill", exact: true });
    await expect(
      page.getByRole("button", { name: "Kill", exact: true }),
    ).toHaveCount(1);
    await expectAlignedButtons(header, [compact, kill]);

    await header.getByRole("button", { name: "Close task details" }).click();
    await page.locator(".btn-banner-end").click();
    await taskDetailsToggle(page).click();

    const archive = header.getByRole("button", {
      name: "Archive",
      exact: true,
    });
    await expectAlignedButtons(header, [compact, archive]);
    await expect(compact).toBeDisabled();
    await expect(compact).toHaveAttribute(
      "title",
      "Available while the task is running",
    );
    const reason = panel.getByText("Available while the task is running", {
      exact: true,
    });
    await expect(reason).toBeVisible();
    await page.setViewportSize({ width: 390, height: 420 });
    await expectTaskSettingsScroll(panel, [compact, reason]);
  });
});
