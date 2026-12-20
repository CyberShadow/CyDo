import {
  readMockCapture,
  type MockCaptureApi,
} from "../../web/src/test-support/appendLogs";
import { writeFileSync } from "fs";
import {
  assistantText,
  enterSession,
  expect,
  responseTimeout,
  sendMessage,
  taskDetailsToggle,
  test,
  type Page,
  currentTaskTid,
  killResumableTask,
  killTask,
} from "./fixtures";

type CaptureRecord = { model: string; userText: string | null };

function detailsPanel(page: Page) {
  return page.getByRole("region", { name: "Task details", exact: true });
}

test("draft task details responds to Space and Enter", async ({ page }) => {
  await enterSession(page);
  const toggle = taskDetailsToggle(page);
  const panel = detailsPanel(page);
  await toggle.press("Space");
  await expect(panel).toBeVisible();
  await expect(toggle).toBeFocused();
  await toggle.press("Enter");
  await expect(panel).toBeHidden();
  await expect(toggle).toBeFocused();
});

test("a new task keeps its preset title and custom model across resume", async ({
  page,
  agentType,
}) => {
  const title = "Preset override task";
  const first = "task overrides first probe";
  const resumed = "task overrides resumed probe";
  const models = {
    claude: "claude-sonnet-4-20250514",
    codex: "codex-mini-latest",
    copilot: "claude-sonnet-4.5",
    pi: "anthropic/claude-opus-4-6",
    agy: "gemini-4-carbon",
    opencode: "anthropic/claude-opus-4-6",
  } as const;
  const timeout = responseTimeout(agentType);
  const model = models[agentType];
  const captureApi: MockCaptureApi | null =
    agentType === "codex"
      ? "openai"
      : agentType === "agy"
        ? "gemini"
        : agentType === "copilot"
          ? null
          : "anthropic";
  const start = captureApi
    ? readMockCapture<CaptureRecord>(captureApi).length
    : 0;
  const bar = page.locator(".task-bar:visible");
  const expectModel = async (
    probe: string,
    since: number,
    sessionStart: boolean,
  ) => {
    if (!captureApi) {
      await expect(bar.locator(".banner-model")).toHaveText(model, { timeout });
      return;
    }
    await expect
      .poll(
        () =>
          readMockCapture<CaptureRecord>(captureApi)
            .slice(since)
            .find(({ userText }) =>
              sessionStart
                ? userText?.startsWith("[SYSTEM: Session start:") &&
                  userText.includes(probe)
                : userText === probe,
            )?.model,
        { timeout },
      )
      .toBe(model.replace(/^anthropic\//, ""));
  };

  await enterSession(page);
  await taskDetailsToggle(page).click();
  await page.getByRole("textbox", { name: "Title", exact: true }).fill(title);
  await page
    .getByRole("combobox", { name: "Model", exact: true })
    .selectOption("custom");
  await page.getByRole("textbox", { name: "Custom model" }).fill(model);
  await taskDetailsToggle(page).click();
  await sendMessage(page, first);
  await expect(assistantText(page, first)).toBeVisible({ timeout });
  await expect(bar.locator(".task-bar-title")).toHaveText(title);
  await expectModel(first, start, true);

  await killResumableTask(bar, currentTaskTid(page));
  await bar.getByRole("button", { name: "Resume", exact: true }).click();
  const resumeStart = captureApi
    ? readMockCapture<CaptureRecord>(captureApi).length
    : 0;
  await sendMessage(page, resumed);
  await expect(assistantText(page, resumed)).toBeVisible({ timeout });
  await expectModel(resumed, resumeStart, false);
});

// Copilot does not expose the conversation request model in the mock API capture.
test(
  "a model edited on a dead task is used after Resume",
  { tag: "@no-copilot" },
  async ({ page, agentType }) => {
    const first = "dead task model initial probe";
    const resumed = "dead task model resumed probe";
    const models = {
      claude: "claude-opus-4-8",
      codex: "gpt-5.3-codex",
      pi: "anthropic/claude-opus-4-6",
      agy: "gemini-4-carbon",
      opencode: "anthropic/claude-opus-4-6",
    };
    if (agentType === "copilot") throw new Error("Copilot has no API capture");
    const model = models[agentType];
    const requestedModel = model.replace(/^anthropic\//, "");
    const captureApi: MockCaptureApi =
      agentType === "codex"
        ? "openai"
        : agentType === "agy"
          ? "gemini"
          : "anthropic";
    const timeout = responseTimeout(agentType);
    const start = readMockCapture<CaptureRecord>(captureApi).length;

    let saved = false;
    page.on("websocket", (socket) => {
      if (new URL(socket.url()).pathname !== "/_/ws") return;
      socket.on("framereceived", ({ payload }) => {
        const frame = JSON.parse(payload.toString());
        if (
          (frame.type === "task_updated" ||
            frame.type === "task_catalog_updated") &&
          frame.task.overrides?.model_class === model
        )
          saved = true;
      });
    });
    await enterSession(page);
    await sendMessage(page, first);
    await expect(assistantText(page, first)).toBeVisible({ timeout });
    const initialRequest = readMockCapture<CaptureRecord>(captureApi)
      .slice(start)
      .find(
        ({ userText }) =>
          userText?.startsWith("[SYSTEM: Session start:") &&
          userText.includes(first),
      );
    expect(initialRequest?.model).toBeTruthy();
    expect(initialRequest?.model).not.toBe(requestedModel);

    const bar = page.locator(".task-bar:visible");
    const resume = bar.getByRole("button", { name: "Resume", exact: true });
    await killTask(bar);
    await expect(resume).toBeVisible();
    await taskDetailsToggle(page).click();
    const panel = detailsPanel(page);
    await panel
      .getByRole("combobox", { name: "Model", exact: true })
      .selectOption("custom");
    const custom = panel.getByRole("textbox", { name: "Custom model" });
    await custom.fill(model);
    await custom.press("Enter");
    await expect.poll(() => saved).toBe(true);
    await expect(
      panel.getByRole("button", { name: "Reset Model" }),
    ).toBeVisible();
    await taskDetailsToggle(page).click();

    const resumeStart = readMockCapture<CaptureRecord>(captureApi).length;
    await resume.click();
    await sendMessage(page, resumed);
    await expect(assistantText(page, resumed)).toBeVisible({ timeout });
    await expect
      .poll(
        () =>
          readMockCapture<CaptureRecord>(captureApi)
            .slice(resumeStart)
            .find(({ userText }) => userText === resumed)?.model,
        { timeout },
      )
      .toBe(requestedModel);
  },
);

const restrictedTest = test.extend({
  cydoConfig: `default_agent: claude
agents:
  claude:
    driver: claude
    sandbox:
      allow_privileged_task_overrides: true
  restricted:
    driver: claude
    sandbox:
      allow_privileged_task_overrides: false
workspaces:
  local:
    root: /tmp/cydo-test-workspace
`,
});

// The fixture enables system prompt edits on Claude.
restrictedTest(
  "commits existing task text fields only on Enter or blur",
  { tag: "@claude-only" },
  async ({ page, agentType }) => {
    const writes: unknown[] = [];
    page.on("websocket", (socket) => {
      if (new URL(socket.url()).pathname !== "/_/ws") return;
      socket.on("framesent", ({ payload }) => {
        const frame = JSON.parse(payload.toString());
        if (frame.type === "set_task_overrides") writes.push(frame.overrides);
      });
    });
    await enterSession(page);
    const prompt = "Probe the existing task settings keyboard";
    await sendMessage(page, prompt);
    await expect(assistantText(page, prompt)).toBeVisible({
      timeout: responseTimeout(agentType),
    });
    const bar = page.locator(".task-bar:visible");
    await killTask(bar);
    await expect(
      bar.getByRole("button", { name: "Resume", exact: true }),
    ).toBeVisible();
    await taskDetailsToggle(page).click();
    const panel = detailsPanel(page);
    await panel
      .getByRole("combobox", { name: "Model", exact: true })
      .selectOption("custom");
    const model = panel.getByRole("textbox", { name: "Custom model" });
    const effort = panel.getByLabel("Effort", { exact: true });
    const finalModel = "claude-opus-4-8";
    const finalEffort = "low";
    const finalTemplate = "Use concise examples.";
    const type = async (
      control: ReturnType<typeof panel.getByLabel>,
      value: string,
    ) => {
      await control.focus();
      await control.press("Control+a");
      await page.keyboard.type(value);
      await expect(control).toHaveValue(value);
      await expect(control).toBeFocused();
    };

    await type(model, finalModel);
    expect(writes).toEqual([]);
    await model.press("Enter");
    const modelOverride = { model_class: finalModel };
    await expect.poll(() => writes).toEqual([modelOverride]);

    await type(effort, finalEffort);
    expect(writes).toEqual([modelOverride]);
    await effort.press("Tab");
    const effortOverride = { ...modelOverride, effort: finalEffort };
    await expect.poll(() => writes).toEqual([modelOverride, effortOverride]);

    await panel
      .getByRole("button", { name: "Edit template", exact: true })
      .click();
    const template = panel.getByRole("textbox", { name: "Prompt template" });
    await type(template, finalTemplate);
    expect(writes).toEqual([modelOverride, effortOverride]);
    await template.press("Shift+Enter");
    await expect(template).toHaveValue(finalTemplate + "\n");
    expect(writes).toEqual([modelOverride, effortOverride]);
    await template.press("Enter");
    await expect
      .poll(() => writes)
      .toEqual([
        modelOverride,
        effortOverride,
        { ...effortOverride, system_prompt_template: finalTemplate + "\n" },
      ]);
  },
);

// The fixture configures both Claude agents and their privileged override policies.
restrictedTest(
  "keeps an open template editable while a keyboard entry change is pending",
  { tag: "@claude-only" },
  async ({ page }) => {
    let release: (() => void) | undefined;
    await page.routeWebSocket(
      (url) => url.pathname === "/_/ws",
      (socket) => {
        const server = socket.connectToServer();
        socket.onMessage((frame) => {
          const message = JSON.parse(frame.toString());
          if (
            message.type === "set_draft_selection" &&
            message.selection_overrides === undefined
          ) {
            release = () => server.send(frame);
            return;
          }
          server.send(frame);
        });
      },
    );
    await enterSession(page);
    await page
      .locator(".input-textarea:visible")
      .fill("Keep a persisted draft during a settings transition");
    await expect(page).toHaveURL(/\/task\/\d+/);
    await taskDetailsToggle(page).click();
    const form = detailsPanel(page).getByRole("group", {
      name: "Task settings",
      exact: true,
    });
    await form
      .getByRole("button", { name: "Edit template", exact: true })
      .click();
    const editor = form.getByRole("textbox", { name: "Prompt template" });
    await editor.fill("Custom template");
    const preview = form.locator("pre.task-settings-prompt-body");
    await form.getByRole("button", { name: "Preview", exact: true }).click();
    await expect(preview).toContainText("Custom template");
    await form
      .getByRole("button", { name: "Edit template", exact: true })
      .click();
    const picker = page.locator(".task-type-picker");
    for (
      let i = 0;
      i < 30 && !(await picker.evaluate((el) => document.activeElement === el));
      i++
    ) {
      await page.keyboard.press("Tab");
    }
    await expect(picker).toBeFocused();
    await page.keyboard.press("ArrowDown");
    await expect.poll(() => release !== undefined).toBe(true);
    try {
      await expect(page.locator(".agent-picker option:checked")).toHaveText(
        /^Default for /,
      );
      await expect(editor).toBeEnabled();
      await expect(editor).toHaveValue("Custom template");
    } finally {
      release!();
    }
    await expect(
      form.getByRole("button", { name: "Edit template", exact: true }),
    ).toBeEnabled();
    await form.getByRole("button", { name: "Preview", exact: true }).click();
    await expect(preview).toBeVisible();
  },
);

// The fixture configures both Claude agents and their privileged override policies.
restrictedTest(
  "a refused picker must preserve a peer model edit",
  { tag: "@claude-only" },
  async ({ page, context }) => {
    let releasePicker: (() => void) | undefined;
    let peerObserved = false;
    const replacements: Record<string, unknown>[] = [];
    await page.routeWebSocket(
      (url) => url.pathname === "/_/ws",
      (browserSocket) => {
        const serverSocket = browserSocket.connectToServer();
        browserSocket.onMessage((frame) => {
          const message = JSON.parse(frame.toString());
          if (
            message.type === "set_draft_selection" &&
            message.agent_name === "restricted"
          ) {
            releasePicker = () => serverSocket.send(frame);
            return;
          }
          if (
            message.type === "set_draft_selection" &&
            message.selection_overrides !== undefined
          )
            replacements.push(message.selection_overrides);
          serverSocket.send(frame);
        });
        serverSocket.onMessage((frame) => {
          const message = JSON.parse(frame.toString());
          if (
            (message.type === "task_updated" ||
              message.type === "task_catalog_updated") &&
            message.task.overrides?.model_class === "peer-model"
          )
            peerObserved = true;
          browserSocket.send(frame);
        });
      },
    );
    await enterSession(page);
    await taskDetailsToggle(page).click();
    await page
      .getByRole("button", { name: "Edit template", exact: true })
      .click();
    await page
      .getByRole("textbox", { name: "Prompt template" })
      .fill("Stored custom prompt");
    await expect(
      page.getByRole("button", { name: "Reset template" }),
    ).toBeVisible();
    await expect(page).toHaveURL(/\/task\/\d+/);
    await expect(
      page.getByRole("button", { name: "Reset template" }),
    ).toBeEnabled();

    const peer = await context.newPage();
    await peer.goto(page.url());
    await taskDetailsToggle(peer).click();
    await expect(
      peer.getByRole("button", { name: "Reset template" }),
    ).toBeVisible();
    await page.locator(".agent-picker").selectOption("restricted");
    await expect.poll(() => releasePicker !== undefined).toBe(true);
    const model = page.getByRole("combobox", { name: "Model", exact: true });
    await peer
      .getByRole("combobox", { name: "Model", exact: true })
      .selectOption("custom");
    await peer
      .getByRole("textbox", { name: "Custom model" })
      .fill("peer-model");
    await expect.poll(() => peerObserved).toBe(true);
    releasePicker!();
    await expect(
      page
        .getByRole("alert")
        .filter({ hasText: "sandbox.allow_privileged_task_overrides" }),
    ).toBeVisible();
    await expect(model).toBeEnabled();
    await expect(
      page.getByRole("textbox", { name: "Custom model" }),
    ).toHaveValue("peer-model");
    await page.getByRole("button", { name: "Reset template" }).click();
    await expect.poll(() => replacements.length).toBe(2);
    expect(replacements.at(-1)).toEqual({ model_class: "peer-model" });
  },
);

test("Send uses the saved title after a later title is rejected", async ({
  page,
  agentType,
}) => {
  let writes = 0;
  let savedTitleObserved = false;
  const submissions: string[] = [];
  const savedTitle = "Saved task title";
  const prompt = 'Please reply with "title-unchanged"';
  await page.routeWebSocket(
    (url) => url.pathname === "/_/ws",
    (socket) => {
      const server = socket.connectToServer();
      socket.onMessage((raw) => {
        const message = JSON.parse(raw.toString());
        if (message.type === "set_task_title") writes++;
        if (message.type === "seal_draft") submissions.push(message.text);
        server.send(raw);
      });
      server.onMessage((raw) => {
        const message = JSON.parse(raw.toString());
        if (message.type === "title_update" && message.title === savedTitle)
          savedTitleObserved = true;
        socket.send(raw);
      });
    },
  );
  await enterSession(page);
  const settings = taskDetailsToggle(page);
  await settings.click();
  await page
    .getByRole("textbox", { name: "Title", exact: true })
    .fill(savedTitle);
  await expect.poll(() => savedTitleObserved).toBe(true);
  await expect(page.locator(".task-bar-title:visible")).toHaveAttribute(
    "title",
    savedTitle,
  );
  await page
    .getByRole("textbox", { name: "Title", exact: true })
    .fill("x".repeat(200));
  const error = detailsPanel(page)
    .getByRole("alert")
    .filter({ hasText: "Title must be under 200 characters" });
  await expect(error).toBeVisible();
  await page.setViewportSize({ width: 1440, height: 900 });
  await expect
    .poll(() =>
      error.evaluate((alert) => {
        const control = alert
          .closest(".task-settings-field")!
          .querySelector("input")!;
        return (
          alert.getBoundingClientRect().left -
          control.getBoundingClientRect().left
        );
      }),
    )
    .toBe(0);
  await settings.click();
  await expect(detailsPanel(page)).toBeHidden();
  await page.locator(".input-box textarea:visible").fill(prompt);
  const send = page.locator(".btn-send:visible");
  await expect(send).toBeEnabled();
  await send.click();
  await expect(assistantText(page, "title-unchanged")).toBeVisible({
    timeout: responseTimeout(agentType),
  });
  await expect(page.locator(".user-message", { hasText: prompt })).toHaveCount(
    1,
  );
  await expect(page.locator(".task-bar-title:visible")).toHaveAttribute(
    "title",
    savedTitle,
  );
  expect(writes).toBe(2);
  expect(submissions).toEqual([prompt]);
});

async function expectRejectedTemplateInView(
  page: Page,
  kind: "First message" | "System prompt",
  width: 390 | 1440,
) {
  await enterSession(page);
  await page.setViewportSize({ width, height: width === 390 ? 844 : 900 });
  const message = 'Please reply with "template-refused-delivery"';
  await page.locator(".input-textarea:visible").fill(message);
  await expect(page).toHaveURL(/\/task\/\d+/);
  const toggle = taskDetailsToggle(page);
  const panel = detailsPanel(page);
  await toggle.click();
  const prompt = panel.getByRole("button", { name: kind, exact: true });
  const editor = panel.getByRole("button", { name: "Edit template" });
  const template = panel.getByRole("textbox", { name: "Prompt template" });
  const rejected = "{{ read_only }}";
  await prompt.click();
  await editor.click();
  await template.fill(rejected);
  const error = panel
    .getByRole("alert")
    .filter({ hasText: `${kind} template` });
  await expect(error).toContainText("read_only");
  await toggle.click();
  await toggle.click();
  await expect(prompt).toHaveAttribute("aria-pressed", "true");
  await expect(editor).toHaveAttribute("aria-pressed", "true");
  await expect(template).toHaveValue(rejected);
  await expect(error).toBeInViewport({ ratio: 1 });
  await expect
    .poll(() =>
      error.evaluate((alert) => {
        const scrollport = alert.closest<HTMLElement>(".task-panel-body")!;
        const innerBottom =
          scrollport.getBoundingClientRect().top +
          scrollport.clientTop +
          scrollport.clientHeight;
        const inset = parseFloat(
          getComputedStyle(scrollport).getPropertyValue(
            "--task-panel-section-inset",
          ),
        );
        return innerBottom - alert.getBoundingClientRect().bottom - inset;
      }),
    )
    .toBeGreaterThanOrEqual(0);

  await toggle.click();
  await expect(page.locator(".btn-send:visible").first()).toBeEnabled();
  await page.locator(".input-textarea:visible").press("Enter");
  await expect(assistantText(page, "template-refused-delivery")).toBeVisible({
    timeout: responseTimeout("claude"),
  });
  await expect(page.locator(".user-message", { hasText: message })).toHaveCount(
    1,
  );
}

// The fixture configures both Claude agents and their privileged override policies.
restrictedTest(
  "the rejected first message template stays visible before Send on mobile",
  { tag: "@claude-only" },
  async ({ page }) => {
    await expectRejectedTemplateInView(page, "First message", 390);
  },
);

// The fixture configures both Claude agents and their privileged override policies.
restrictedTest(
  "the rejected system prompt template stays visible before Send on mobile",
  { tag: "@claude-only" },
  async ({ page }) => {
    await expectRejectedTemplateInView(page, "System prompt", 390);
  },
);

// The fixture configures both Claude agents and their privileged override policies.
restrictedTest(
  "the rejected first message template stays visible before Send on desktop",
  { tag: "@claude-only" },
  async ({ page }) => {
    await expectRejectedTemplateInView(page, "First message", 1440);
  },
);

// The fixture configures both Claude agents and their privileged override policies.
restrictedTest(
  "the rejected system prompt template stays visible before Send on desktop",
  { tag: "@claude-only" },
  async ({ page }) => {
    await expectRejectedTemplateInView(page, "System prompt", 1440);
  },
);

// This reload case attaches an image using the vision-capable Claude and Pi fixtures.
test(
  "a U+FEFF-only title survives draft reload",
  { tag: ["@claude-only", "@pi-only"] },
  async ({ page }) => {
    const title = "\ufeff";
    let persisted = false;
    let cleared = false;
    await page.routeWebSocket(
      (url) => url.pathname === "/_/ws",
      (socket) => {
        const server = socket.connectToServer();
        server.onMessage((raw) => {
          const frame = JSON.parse(raw.toString());
          if (frame.type === "title_update" && frame.title === title)
            persisted = true;
          if (frame.type === "title_update" && frame.title === "")
            cleared = true;
          socket.send(raw);
        });
      },
    );
    await enterSession(page);
    const settings = taskDetailsToggle(page);
    const input = page.getByRole("textbox", { name: "Title", exact: true });
    const reset = page.getByRole("button", {
      name: "Reset Title",
      exact: true,
    });
    await settings.click();
    await input.fill(title);
    await expect(page).toHaveURL(/\/task\/\d+/);
    await expect.poll(() => persisted).toBe(true);
    await expect(reset).toBeVisible();
    await expect(page.locator(".task-bar-title:visible")).toHaveAttribute(
      "title",
      title,
    );

    await page.reload();
    await expect(page.locator(".task-bar-title:visible")).toHaveAttribute(
      "title",
      title,
    );
    await expect(settings).toHaveAttribute("data-modified", /.*/);
    await settings.click();
    await expect(input).toHaveValue(title);
    await expect(reset).toBeVisible();
    await expect(page.locator(".input-textarea:visible")).toHaveValue("");
    const taskUrl = page.url();
    await taskDetailsToggle(page).click();
    const chooser = page.waitForEvent("filechooser");
    await page.getByRole("button", { name: "Attach images" }).click();
    await (await chooser).element().setInputFiles({
      name: "test.png",
      mimeType: "image/png",
      buffer: Buffer.from(
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8/5+hHgAHggJ/PchI7wAAAABJRU5ErkJggg==",
        "base64",
      ),
    });
    const attachment = page.locator(".image-preview img");
    await expect(attachment).toBeVisible();
    await taskDetailsToggle(page).click();
    await reset.click();
    await expect(settings).not.toHaveAttribute("data-modified", /.*/);
    await expect.poll(() => cleared).toBe(true);
    await expect(attachment).toBeVisible();
    await expect(page).toHaveURL(taskUrl);
    await page.reload();
    await expect(page).toHaveURL(taskUrl);
    await expect(page.locator(".input-textarea:visible")).toHaveValue("");
  },
);

test("Send stays disabled until the title receipt arrives", async ({
  page,
}) => {
  let release: (() => void) | undefined;
  let titleWriteId: string | undefined;
  let firstSeal: { text: string; composer: string } | undefined;
  const original = "The draft before editing the title";
  const laterText = "Text edited while the title receipt is pending";
  await page.routeWebSocket(
    (url) => url.pathname === "/_/ws",
    (socket) => {
      const server = socket.connectToServer();
      socket.onMessage((raw) => {
        const frame = JSON.parse(raw.toString());
        if (frame.type === "set_task_title")
          titleWriteId = frame.correlation_id;
        if (frame.type === "seal_draft")
          firstSeal = { text: frame.text, composer: frame.composer };
        server.send(raw);
      });
      server.onMessage((raw) => {
        const frame = JSON.parse(raw.toString());
        if (
          frame.type === "task_write_result" &&
          frame.correlation_id === titleWriteId
        )
          release = () => socket.send(raw);
        else socket.send(raw);
      });
    },
  );
  await enterSession(page);
  const input = page.locator(".input-box textarea:visible");
  await input.fill(original);
  await expect(page).toHaveURL(/\/task\/\d+/);
  await taskDetailsToggle(page).click();
  await page.getByRole("textbox", { name: "Title", exact: true }).fill("Title");
  await expect.poll(() => release !== undefined).toBe(true);
  await taskDetailsToggle(page).click();
  const send = page.locator(".btn-send:visible");
  await expect(send).toBeDisabled();
  await expect(input).toHaveValue(original);
  await input.fill(laterText);
  await expect(send).toBeDisabled();
  expect(firstSeal).toBeUndefined();

  release!();
  await expect(send).toBeEnabled();
  expect(firstSeal).toBeUndefined();
  await send.click();
  await expect(input).toHaveValue("");
  await expect.poll(() => firstSeal).toEqual({ text: laterText, composer: "" });
});

test("a rejected title write leaves the composer ready to send", async ({
  page,
}) => {
  let release: (() => void) | undefined;
  let textSaved = false;
  const outgoingMessages: unknown[] = [];
  const original = "Draft to keep if the title write fails";
  await page.routeWebSocket(
    (url) => url.pathname === "/_/ws",
    (socket) => {
      const server = socket.connectToServer();
      socket.onMessage((raw) => {
        const frame = JSON.parse(raw.toString());
        if (frame.type === "set_task_title" && release === undefined) {
          release = () => server.send(raw);
          return;
        }
        if (frame.type === "seal_draft") {
          outgoingMessages.push(frame.text);
        }
        server.send(raw);
      });
      server.onMessage((raw) => {
        const frame = JSON.parse(raw.toString());
        if (frame.type === "task_write_result") textSaved = true;
        socket.send(raw);
      });
    },
  );
  await enterSession(page);
  const input = page.locator(".input-box textarea:visible");
  await input.fill(original);
  await expect(page).toHaveURL(/\/task\/\d+/);
  await expect.poll(() => textSaved).toBe(true);
  await taskDetailsToggle(page).click();
  await page
    .getByRole("textbox", { name: "Title", exact: true })
    .fill("x".repeat(200));
  await expect.poll(() => release !== undefined).toBe(true);
  await taskDetailsToggle(page).click();
  const send = page.locator(".btn-send:visible");
  await expect(send).toBeDisabled();
  await expect(input).toHaveValue(original);
  release!();
  await expect(
    page
      .getByRole("alert")
      .filter({ hasText: "Title must be under 200 characters" })
      .first(),
  ).toBeVisible();
  await expect(input).toBeEnabled();
  expect(outgoingMessages).toEqual([]);
  await expect(input).toHaveValue(original);
  await page
    .getByRole("textbox", { name: "Title", exact: true })
    .fill("Valid title");
  await taskDetailsToggle(page).click();
  await send.click();
  await expect.poll(() => outgoingMessages).toEqual([original]);
});
// Claude and Pi have image-capable fixtures for exercising the upload gate.
test(
  "Send stays disabled while an image upload is outstanding",
  { tag: ["@claude-only", "@pi-only"] },
  async ({ page }) => {
    let uploadStarted = false;
    const uploadGate = Promise.withResolvers<void>();
    let submitted: unknown;
    const prompt = "Include this image in the message";
    await page.route(
      (url) => url.pathname === "/_/api/draft-image",
      async (route) => {
        if (route.request().method() === "POST") {
          uploadStarted = true;
          await uploadGate.promise;
        }
        await route.continue();
      },
    );
    page.on("websocket", (socket) => {
      if (new URL(socket.url()).pathname !== "/_/ws") return;
      socket.on("framesent", ({ payload }) => {
        const frame = JSON.parse(payload.toString());
        if (frame.type === "seal_draft") submitted = frame.image_ids;
      });
    });
    await enterSession(page);
    const input = page.locator(".input-textarea:visible");
    const send = page.locator(".btn-send:visible");
    await input.fill(prompt);
    await expect(send).toBeEnabled();

    try {
      const chooser = page.waitForEvent("filechooser");
      await page.getByRole("button", { name: "Attach images" }).click();
      await (await chooser).element().setInputFiles({
        name: "test.png",
        mimeType: "image/png",
        buffer: Buffer.from(
          "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8/5+hHgAHggJ/PchI7wAAAABJRU5ErkJggg==",
          "base64",
        ),
      });
      await expect.poll(() => uploadStarted).toBe(true);
      await expect(send).toBeDisabled();
      await expect(input).toHaveValue(prompt);
      expect(submitted).toBeUndefined();
    } finally {
      uploadGate.resolve();
    }

    const preview = page.locator(".image-preview img");
    await expect(preview).toHaveAttribute("src", /^\/_\/api\/draft-image\?/);
    const imageId = new URL(
      (await preview.getAttribute("src"))!,
      page.url(),
    ).searchParams.get("id");
    expect(imageId).toBeTruthy();
    await expect(send).toBeEnabled();
    expect(submitted).toBeUndefined();
    await send.click();
    await expect.poll(() => submitted).toEqual([imageId]);
  },
);

// Claude permits pinning an explicit live model after default rendering fails.
test(
  "fresh task details can pin a model after a padded default reload",
  { tag: "@claude-only" },
  async ({ page, agentType }) => {
    const timeout = responseTimeout(agentType);
    const snapshots = new Map<number, { status: string; model: string }>();
    let settings: { defaults: { error?: string } } | undefined;
    page.on("websocket", (socket) => {
      if (new URL(socket.url()).pathname !== "/_/ws") return;
      socket.on("framereceived", ({ payload }) => {
        const frame = JSON.parse(payload.toString());
        if (
          frame.type === "task_updated" ||
          frame.type === "task_catalog_updated"
        )
          snapshots.set(frame.task.tid, frame.task.live_model);
        if (frame.type === "task_settings") settings = frame;
      });
    });

    await enterSession(page);
    const baseline = "Task details before an invalid model default";
    await sendMessage(page, baseline);
    await expect(assistantText(page, baseline)).toBeVisible({ timeout });
    await expect(page.locator(".btn-stop:visible")).toHaveCount(0, { timeout });
    const tid = currentTaskTid(page);
    await expect
      .poll(() => snapshots.get(tid)?.status, { timeout })
      .toBe("synced");
    writeFileSync(
      "/tmp/playwright-home/.config/cydo/task-types.yaml",
      `task_types:
  conversation:
    model_class: "{{ ' large ' }}"
`,
    );
    await expect
      .poll(() => snapshots.get(tid)?.status, { timeout })
      .toBe("refused");

    await page.reload();
    await expect(assistantText(page, baseline)).toBeVisible({ timeout });
    await taskDetailsToggle(page).click();
    const panel = detailsPanel(page);
    const model = panel.getByRole("combobox", { name: "Model", exact: true });
    const error = "Remove leading or trailing whitespace";
    await expect(
      panel.getByRole("alert").filter({ hasText: error }),
    ).toBeVisible({ timeout: 15_000 });
    expect(settings?.defaults.error).toContain(error);
    await expect(model).toBeEnabled();
    await expect(panel.getByLabel("Effort", { exact: true })).toBeEnabled();
    await model.selectOption("custom");
    const pin = "claude-opus-4-8";
    const custom = panel.getByRole("textbox", { name: "Custom model" });
    await custom.fill(pin);
    await custom.press("Enter");
    await expect
      .poll(() => snapshots.get(tid), { timeout })
      .toMatchObject({
        status: "synced",
        model: pin,
      });

    const prompt = "Task details after pinning a valid model";
    await sendMessage(page, prompt);
    await expect(assistantText(page, prompt)).toBeVisible({ timeout });
    expect(
      readMockCapture<CaptureRecord>("anthropic").find(
        ({ userText }) => userText === prompt,
      )?.model,
    ).toBe(pin);
  },
);
