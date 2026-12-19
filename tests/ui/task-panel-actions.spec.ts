import {
  assistantText,
  currentTaskTid,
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
  const taskId = `#${currentTaskTid(page)}`;
  await page.context().grantPermissions(["clipboard-read", "clipboard-write"], {
    origin: new URL(page.url()).origin,
  });
  await page.bringToFront();
  if (!mobile) {
    await expectCopyFeedback(bar.getByRole("button", { name: taskId, exact: true }));
  }
  const files = bar.getByRole("button", { name: "Files 1", exact: true });
  await expectIconGeometry(files, 14, mobile);
  if (!mobile) await expect(files).toHaveText("1");
  await expectIconGeometry(
    bar.getByRole("button", { name: "End", exact: true }),
    16,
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
  await expectIconGeometry(toggle, 16);

  const panel = page.getByRole("region", { name: "Task details" });
  await toggle.click();
  const header = panel.locator(":scope > header");
  await expectIconGeometry(
    (mobile ? header : bar).getByRole("button", { name: "Pause", exact: true }),
    16,
  );
  const compact = header.getByRole("button", { name: "Compact", exact: true });
  await expect(compact).toBeEnabled({ timeout: responseTimeout(agentType) });
  await expectIconGeometry(
    header.getByRole("button", { name: "Close task details" }),
    16,
  );
  const panelId = header.getByRole("button", { name: taskId, exact: true });
  const compactBox = await compact.boundingBox();
  await expectCopyFeedback(panelId);
  expect(await compact.boundingBox()).toEqual(compactBox);
  await expect(panelId).toHaveAttribute("title", "Copy task ID");
  return { panel, header, compact };
}

async function expectCopyFeedback(button: Locator) {
  const box = await button.boundingBox();
  expect(box).not.toBeNull();
  await button.click();
  await expect(button).toHaveAttribute("title", "Copied!");
  await expect(button.locator("svg")).toBeVisible();
  expect(await button.boundingBox()).toEqual(box);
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
    await expectIconGeometry(
      page.getByRole("button", { name: "Kill", exact: true }),
      16,
    );
    await expectAlignedButtons(header, [compact]);
    // strengthen: show the context-window meter before Compact
    await expect(header.getByText(/\d+% · .+ \/ .+/)).toBeVisible();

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
    await expectIconGeometry(kill, 16);
    await expectAlignedButtons(header, [compact, kill]);
    for (const control of [
      header.getByText("Task", { exact: true }),
      header.getByTitle("Copy task ID"),
      compact,
    ]) {
      await expect(control).toHaveCSS("white-space", "nowrap");
      await expect(control).toHaveCSS("flex-shrink", "0");
      await expect(control).toBeInViewport({ ratio: 1 });
    }

    const menu = page.locator(".kill-menu");
    await kill.click();
    await expect(menu).toBeVisible();
    await page.keyboard.down("Escape");
    await expect(menu).toHaveCount(0);
    await page.keyboard.down("Escape");
    await page.keyboard.up("Escape");
    await expect(panel).toBeVisible();

    await kill.click();
    await expect(menu).toBeVisible();
    await page.setViewportSize({ width: 1280, height: 844 });
    await expect(menu).toHaveCount(0);
    await page.keyboard.press("Escape");
    await expect(panel).toBeHidden();

    await page.setViewportSize({ width: 390, height: 844 });
    await taskDetailsToggle(page).click();
    await expect(kill).toHaveAttribute("aria-expanded", "false");
    await expect(menu).toHaveCount(0);

    await header.getByRole("button", { name: "Close task details" }).click();
    await page.locator(".btn-banner-end").click();
    await expectIconGeometry(
      page.getByRole("button", { name: "Resume", exact: true }),
      16,
    );
    await taskDetailsToggle(page).click();

    const archive = header.getByRole("button", {
      name: "Archive",
      exact: true,
    });
    await expectIconGeometry(archive, 16);
    await expectAlignedButtons(header, [compact, archive]);
    await expect(compact).toBeDisabled();
    await expect(compact).toHaveAttribute(
      "title",
      "Available while the task is running",
    );
    await expect(
      panel.getByText("Available while the task is running"),
    ).toHaveCount(0);
    await page.setViewportSize({ width: 390, height: 420 });
    await expectTaskSettingsScroll(panel, [compact]);
  });
});
