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

async function openActions(page: Page, agentType: AgentType, mobile: boolean) {
  await enterSession(page);
  await sendMessage(page, "codex filechange create fixture");
  await expect(assistantText(page, "Done.")).toBeVisible({
    timeout: responseTimeout(agentType),
  });

  const bar = page.locator(".task-bar:visible");
  await expectIconGeometry(
    bar.getByRole("button", { name: "Files 1", exact: true }),
    14,
    mobile,
  );
  await expectIconGeometry(
    bar.getByRole("button", { name: "Conversation overview", exact: true }),
    14,
  );
  await expectIconGeometry(
    bar.getByRole("button", { name: /^Switch to .* theme$/ }),
    16,
  );
  if (mobile) {
    await expectIconGeometry(
      bar.getByRole("button", { name: "Toggle sidebar", exact: true }),
      16,
    );
  }
  const toggle = taskDetailsToggle(page);
  await expectSquareButton(toggle);

  const panel = page.getByRole("region", { name: "Task details" });
  await toggle.click();
  const header = panel.locator(":scope > header");
  const compact = header.getByRole("button", { name: "Compact", exact: true });
  await expect(compact).toBeEnabled({ timeout: responseTimeout(agentType) });
  await expectIconGeometry(
    header.getByRole("button", { name: "Close task details" }),
    16,
  );
  return { panel, header, compact };
}

async function expectSquareButton(button: Locator) {
  await expect(button).toBeVisible();
  const box = (await button.boundingBox())!;
  expect(box, `${button} dimensions`).toMatchObject({ width: 28, height: 28 });
}

async function expectIconGeometry(button: Locator, size: 14 | 16, square = true) {
  await expect(button).toBeVisible();
  const buttonBox = (await button.boundingBox())!;
  expect(buttonBox, `${button} dimensions`).toMatchObject({
    height: 28,
    ...(square ? { width: 28 } : {}),
  });
  const svg = button.locator("svg");
  await expect(svg).toBeVisible();
  await expect(svg).toHaveAttribute("viewBox", new RegExp(` ${size} ${size}$`));
  const iconBox = (await svg.boundingBox())!;
  const inset = (28 - size) / 2;
  expect(iconBox, `${button} icon dimensions and position`).toMatchObject({
    width: size,
    height: size,
    y: buttonBox.y + inset,
    ...(square ? { x: buttonBox.x + inset } : {}),
  });
  expect(iconBox.x, `${button} icon x`).toBe(Math.round(iconBox.x));
  expect(iconBox.y, `${button} icon y`).toBe(Math.round(iconBox.y));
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
  test.use({ viewport: { width: 1280, height: 800 }, deviceScaleFactor: 1 });

  test("compacts from the header and keeps Kill in the task bar", async ({
    page,
    agentType,
  }) => {
    const { panel, header, compact } = await openActions(page, agentType, false);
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
    deviceScaleFactor: 1,
    isMobile: true,
    hasTouch: true,
  });

  test("aligns Compact with Kill and Archive in the header", async ({
    page,
    agentType,
  }) => {
    const { panel, header, compact } = await openActions(page, agentType, true);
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
