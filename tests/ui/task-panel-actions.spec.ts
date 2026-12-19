import {
  assistantText,
  currentTaskTid,
  enterSession,
  expect,
  expectNativeIcons,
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
  const prompt = "codex filechange create fixture";
  await sendMessage(page, prompt);
  await expect(assistantText(page, "Done.")).toBeVisible({
    timeout: responseTimeout(agentType),
  });

  await expectTranscriptIcons(page, prompt);

  const bar = page.locator(".task-bar:visible");
  const taskId = `#${currentTaskTid(page)}`;
  await page.context().grantPermissions(["clipboard-read", "clipboard-write"], {
    origin: new URL(page.url()).origin,
  });
  await page.bringToFront();
  if (!mobile) {
    await expectCopyFeedback(
      bar.getByRole("button", { name: taskId, exact: true }),
    );
  }
  const files = bar.getByRole("button", { name: "Files 1", exact: true });
  await expectTaskButtonGeometry(files, 14, mobile);
  if (!mobile) await expect(files).toHaveText("1");
  await expectTaskButtonGeometry(
    bar.getByRole("button", { name: "End", exact: true }),
    16,
  );
  await expectTaskButtonGeometry(
    bar.getByRole("button", { name: "Conversation overview", exact: true }),
    14,
  );
  await expectTaskButtonGeometry(
    bar.getByRole("button", { name: /^Switch to .* theme$/ }),
    16,
  );
  if (mobile) {
    await expectTaskButtonGeometry(
      bar.getByRole("button", { name: "Toggle sidebar", exact: true }),
      16,
    );
  }
  const toggle = taskDetailsToggle(page);
  await expectTaskButtonGeometry(toggle, 16);

  await expectNativeIcons(bar);

  const panel = page.getByRole("region", { name: "Task details" });
  await toggle.click();
  const header = panel.locator(":scope > header");
  await expectTaskButtonGeometry(
    (mobile ? header : bar).getByRole("button", { name: "Pause", exact: true }),
    16,
  );
  const compact = header.getByRole("button", { name: "Compact", exact: true });
  await expect(compact).toBeEnabled({ timeout: responseTimeout(agentType) });
  await expectTaskButtonGeometry(
    header.getByRole("button", { name: "Close task details" }),
    16,
  );
  const contextSource = header.getByTitle("View source", { exact: true });
  await expect(contextSource).toBeVisible();
  await expectNativeIcons(contextSource);
  await expectNativeIcons(panel);
  const panelId = header.getByRole("button", { name: taskId, exact: true });
  const compactBox = await compact.boundingBox();
  await expectCopyFeedback(panelId);
  expect(await compact.boundingBox()).toEqual(compactBox);
  await expect(panelId).toHaveAttribute("title", "Copy task ID");
  return { panel, header, compact };
}

async function expectTranscriptIcons(page: Page, submittedPrompt: string) {
  const transcript = page.locator(".message-list:visible");
  const prompt = page.locator(".user-message", {
    hasText: submittedPrompt,
  });
  const wrapper = transcript
    .locator(".message-wrapper")
    .filter({ has: prompt });
  const actions = wrapper.locator(
    ":scope > .message-actions:not(.message-actions-bottom)",
  );
  await wrapper.locator(prompt).hover();
  await expect(actions).toHaveCSS("opacity", "1");
  await expect(actions.getByTitle("View source", { exact: true })).toBeVisible();
  for (const button of await actions.locator(":scope > button").all()) {
    await expectNativeIcons(button);
  }
  const copy = wrapper.locator(".system-user-body > .btn-copy");
  await expect(copy.locator("svg")).toBeVisible();
  await expectNativeIcons(copy);
  await expectNativeIcons(transcript);

  const tool = transcript.locator(".tool-call").filter({
    has: page.locator(".tool-header").getByTitle("View file", { exact: true }),
  });
  const header = tool.locator(".tool-header");
  await header.hover();
  const viewFile = header.getByTitle("View file", { exact: true });
  await expect(viewFile.locator("svg")).toBeVisible();
  await expectNativeIcons(viewFile);
  await expectNativeIcons(header);

  const row = tool.locator(".filechange-change");
  if (!(await row.isVisible())) await header.click();
  const rowCopy = row.getByTitle("Copy to clipboard", { exact: true });
  await rowCopy.hover();
  await expectNativeIcons(rowCopy);
  await expectNativeIcons(row);
}

async function expectCopyFeedback(button: Locator) {
  const box = await button.boundingBox();
  expect(box).not.toBeNull();
  await button.click();
  await expect(button).toHaveAttribute("title", "Copied!");
  await expect(button.locator("svg")).toBeVisible();
  await expectNativeIcons(button);
  expect(await button.boundingBox()).toEqual(box);
}

async function expectTaskButtonGeometry(
  button: Locator,
  size: 14 | 16,
  square = true,
) {
  await expect(button).toBeVisible();
  const buttonBox = (await button.boundingBox())!;
  expect(buttonBox, `${button} dimensions`).toMatchObject({
    height: 28,
    ...(square ? { width: 28 } : {}),
  });
  const svg = button.locator("svg");
  await expect(svg).toBeVisible();
  const iconBox = (await svg.boundingBox())!;
  expect(iconBox, `${button} icon dimensions`).toMatchObject({
    width: size,
    height: size,
  });
  await expectNativeIcons(button);
  expect(iconBox.y + iconBox.height / 2, `${button} icon centre y`).toBe(
    buttonBox.y + buttonBox.height / 2,
  );
  if (square) {
    expect(iconBox.x + iconBox.width / 2, `${button} icon centre x`).toBe(
      buttonBox.x + buttonBox.width / 2,
    );
  }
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
    const { panel, header, compact } = await openActions(
      page,
      agentType,
      false,
    );
    await expect(
      panel.getByRole("button", { name: "Kill", exact: true }),
    ).toHaveCount(0);
    await expectTaskButtonGeometry(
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
    await expectTaskButtonGeometry(kill, 16);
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
    await expectTaskButtonGeometry(
      page.getByRole("button", { name: "Resume", exact: true }),
      16,
    );
    await expectNativeIcons(page.locator(".task-bar:visible"));
    await taskDetailsToggle(page).click();

    const archive = header.getByRole("button", {
      name: "Archive",
      exact: true,
    });
    await expectTaskButtonGeometry(archive, 16);
    await expectNativeIcons(panel);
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
