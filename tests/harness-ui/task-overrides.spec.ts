import { existsSync, readFileSync } from "fs";
import type { WsMessage } from "../../web/src/protocol";
import {
  assistantText,
  enterSession,
  expect,
  flushRendering,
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
function captureRecords(path: string): CaptureRecord[] {
  if (!existsSync(path)) return [];
  return readFileSync(path, "utf8")
    .split("\n")
    .filter(Boolean)
    .map((line) => JSON.parse(line) as CaptureRecord);
}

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
  } as const;
  const timeout = responseTimeout(agentType);
  const model = models[agentType];
  const capturePath =
    agentType === "codex"
      ? process.env.MOCK_OPENAI_CAPTURE
      : agentType === "agy"
        ? process.env.MOCK_GEMINI_CAPTURE
        : agentType === "copilot"
          ? undefined
          : process.env.MOCK_ANTHROPIC_CAPTURE;
  if (agentType !== "copilot" && !capturePath) {
    throw new Error(`API request capture is unset for ${agentType}`);
  }
  const start = capturePath ? captureRecords(capturePath).length : 0;
  const bar = page.locator(".task-bar:visible");
  const expectModel = async (
    probe: string,
    since: number,
    sessionStart: boolean,
  ) => {
    if (!capturePath) {
      await expect(bar.locator(".banner-model")).toHaveText(model, { timeout });
      return;
    }
    await expect
      .poll(
        () =>
          captureRecords(capturePath)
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
  const resumeStart = capturePath ? captureRecords(capturePath).length : 0;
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
    };
    if (agentType === "copilot") throw new Error("Copilot has no API capture");
    const model = models[agentType];
    const requestedModel = model.replace(/^anthropic\//, "");
    const capturePath =
      agentType === "codex"
        ? process.env.MOCK_OPENAI_CAPTURE
        : agentType === "agy"
          ? process.env.MOCK_GEMINI_CAPTURE
          : process.env.MOCK_ANTHROPIC_CAPTURE;
    if (!capturePath)
      throw new Error(`API request capture is unset for ${agentType}`);
    const timeout = responseTimeout(agentType);
    const start = captureRecords(capturePath).length;

    let saved = false;
    page.on("websocket", (socket) => {
      if (new URL(socket.url()).pathname !== "/_/ws") return;
      socket.on("framereceived", ({ payload }) => {
        const frame = JSON.parse(payload.toString());
        if (
          frame.type === "task_updated" &&
          frame.task.overrides?.model_class === model
        )
          saved = true;
      });
    });
    await enterSession(page);
    await sendMessage(page, first);
    await expect(assistantText(page, first)).toBeVisible({ timeout });
    const initialRequest = captureRecords(capturePath)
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

    const resumeStart = captureRecords(capturePath).length;
    await resume.click();
    await sendMessage(page, resumed);
    await expect(assistantText(page, resumed)).toBeVisible({ timeout });
    await expect
      .poll(
        () =>
          captureRecords(capturePath)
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
            message.type === "task_updated" &&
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

test("blocked Send reopens settings and reveals the rejected title", async ({
  page,
}) => {
  let writes = 0;
  let submissions = 0;
  await page.routeWebSocket(
    (url) => url.pathname === "/_/ws",
    (socket) => {
      const server = socket.connectToServer();
      socket.onMessage((raw) => {
        const message = JSON.parse(raw.toString());
        if (message.type === "set_task_title") writes++;
        if (message.type === "message") submissions++;
        server.send(raw);
      });
    },
  );
  await enterSession(page);
  const settings = taskDetailsToggle(page);
  await settings.click();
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
  await page
    .locator(".input-box textarea:visible")
    .fill("This draft is ready to send");
  const send = page.locator(".btn-send:visible");
  await expect(send).toBeEnabled();
  await send.click();
  await expect(error).toBeVisible();
  expect(writes).toBe(1);
  expect(submissions).toBe(0);
  await page
    .getByRole("textbox", { name: "Title", exact: true })
    .fill("Valid title");
  await expect(error).toBeHidden();
  await settings.click();
  await send.click();
  await expect.poll(() => submissions).toBe(1);
});

async function expectRejectedTemplateInView(
  page: Page,
  kind: "First message" | "System prompt",
  width: 390 | 1440,
) {
  await enterSession(page);
  await page.setViewportSize({ width, height: width === 390 ? 844 : 900 });
  await page.locator(".input-textarea:visible").fill("A persisted draft");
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
  await page.locator(".btn-send:visible").click();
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

  const other = kind === "First message" ? "System prompt" : "First message";
  await panel.getByRole("button", { name: other, exact: true }).click();
  await panel.getByRole("button", { name: "Preview", exact: true }).click();
  await expect(error).toHaveCount(0);
  await page.locator(".input-textarea:visible").press("Enter");
  await expect(prompt).toHaveAttribute("aria-pressed", "true");
  await expect(editor).toHaveAttribute("aria-pressed", "true");
  await expect(template).toHaveValue(rejected);
  await expect(error).toContainText("read_only");
  await expect(error).toBeInViewport({ ratio: 1 });
}

// The fixture configures both Claude agents and their privileged override policies.
restrictedTest(
  "blocked Send reveals the rejected first message template on mobile",
  { tag: "@claude-only" },
  async ({ page }) => {
    await expectRejectedTemplateInView(page, "First message", 390);
  },
);

// The fixture configures both Claude agents and their privileged override policies.
restrictedTest(
  "blocked Send reveals the rejected system prompt template on mobile",
  { tag: "@claude-only" },
  async ({ page }) => {
    await expectRejectedTemplateInView(page, "System prompt", 390);
  },
);

// The fixture configures both Claude agents and their privileged override policies.
restrictedTest(
  "blocked Send reveals the rejected first message template on desktop",
  { tag: "@claude-only" },
  async ({ page }) => {
    await expectRejectedTemplateInView(page, "First message", 1440);
  },
);

// The fixture configures both Claude agents and their privileged override policies.
restrictedTest(
  "blocked Send reveals the rejected system prompt template on desktop",
  { tag: "@claude-only" },
  async ({ page }) => {
    await expectRejectedTemplateInView(page, "System prompt", 1440);
  },
);

// Codex tasks refuse image attachments, so the composer disables attaching.
test("a U+FEFF-only title survives draft reload", { tag: "@no-codex" }, async ({ page }) => {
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
        if (frame.type === "title_update" && frame.title === "") cleared = true;
        socket.send(raw);
      });
    },
  );
  await enterSession(page);
  const settings = taskDetailsToggle(page);
  const input = page.getByRole("textbox", { name: "Title", exact: true });
  const reset = page.getByRole("button", { name: "Reset Title", exact: true });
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
});

test("Send retains the text chosen before a delayed title receipt", async ({
  page,
  context,
}) => {
  let release: (() => void) | undefined;
  let titleWriteId: string | undefined;
  let firstMessage: unknown;
  let observedPeer = false;
  const original = "The message I clicked Send on";
  const peerText = "Peer text typed after Send";
  await page.routeWebSocket(
    (url) => url.pathname === "/_/ws",
    (socket) => {
      const server = socket.connectToServer();
      socket.onMessage((raw) => {
        const frame = JSON.parse(raw.toString());
        if (frame.type === "set_task_title")
          titleWriteId = frame.correlation_id;
        if (frame.type === "message")
          firstMessage = frame.content.find(
            (item: { type: string }) => item.type === "text",
          )?.text;
        server.send(raw);
      });
      server.onMessage((raw) => {
        const frame = JSON.parse(raw.toString());
        if (
          frame.type === "task_write_result" &&
          frame.correlation_id === titleWriteId
        )
          release = () => socket.send(raw);
        else {
          if (frame.type === "draft_updated" && frame.text === peerText)
            observedPeer = true;
          socket.send(raw);
        }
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
  await page.locator(".btn-send:visible").click();
  await expect(input).toBeDisabled();
  const peer = await context.newPage();
  await peer.goto(page.url());
  await peer.locator(".input-box textarea:visible").fill(peerText);
  await expect.poll(() => observedPeer).toBe(true);
  await expect(input).toHaveValue(original);
  release!();
  await expect.poll(() => firstMessage).toBeDefined();
  expect(firstMessage).toBe(original);
});

test("a rejected pre-dispatch title keeps the text chosen at Send", async ({
  page,
  context,
}) => {
  let release: (() => void) | undefined;
  let textSaved = false;
  let observedPeer = false;
  const outgoingMessages: unknown[] = [];
  const original = "My original draft to retain if Send fails";
  const peerText = "Peer text arriving during the settings wait";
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
        if (frame.type === "message") {
          outgoingMessages.push(
            frame.content.find((item: { type: string }) => item.type === "text")
              ?.text,
          );
        }
        server.send(raw);
      });
      server.onMessage((raw) => {
        const frame = JSON.parse(raw.toString());
        if (frame.type === "task_write_result") textSaved = true;
        if (frame.type === "draft_updated" && frame.text === peerText)
          observedPeer = true;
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
  await page.locator(".btn-send:visible").click();
  await expect(input).toBeDisabled();
  const peer = await context.newPage();
  await peer.goto(page.url());
  await peer.locator(".input-box textarea:visible").fill(peerText);
  await expect.poll(() => observedPeer).toBe(true);
  await expect(input).toHaveValue(original);
  release!();
  await expect(
    page
      .getByRole("alert")
      .filter({ hasText: "Title must be under 200 characters" }),
  ).toBeVisible();
  await expect(input).toBeEnabled();
  expect(outgoingMessages).toEqual([]);
  await expect(input).toHaveValue(original);
  await page
    .getByRole("textbox", { name: "Title", exact: true })
    .fill("Valid title");
  await taskDetailsToggle(page).click();
  await page.locator(".btn-send:visible").click();
  await expect.poll(() => outgoingMessages).toEqual([original]);
});
// The peer-start race uses the Claude submission path.
test(
  "a peer start preserves this tab's waiting Send",
  { tag: "@claude-only" },
  async ({ page, context, agentType }) => {
    const original = "This message was waiting to send";
    const peerText = "Start this task in the peer tab";
    const checkpointTitle = "Title after the peer start";
    const laterTitle = "Title after history is visible";
    let titleWriteId: string | undefined;
    let heldOriginalFrames: (() => void)[] | undefined = [];
    let sawDraftTitleResult = false;
    let sawLaterWrite = false;
    const outgoing: Pick<WsMessage, "correlation_id" | "content">[] = [];
    let peerSubmission: (typeof outgoing)[number] | undefined;
    let heldPeerFrames: (() => void)[] | undefined = [];
    let sawDuplicate = false;
    const historyErrors: string[] = [];
    const watchHistoryErrors = (tab: typeof page) => {
      const recordHistoryError = (message: string) => {
        if (/Invalid history sequence|does not match user message/.test(message))
          historyErrors.push(message);
      };
      tab.on("pageerror", (error) => recordHistoryError(error.message));
      tab.on("console", (message) => recordHistoryError(message.text()));
    };
    watchHistoryErrors(page);
    await page.routeWebSocket(
      (url) => url.pathname === "/_/ws",
      (socket) => {
        const server = socket.connectToServer();
        socket.onMessage((raw) => {
          const msg: WsMessage = JSON.parse(raw.toString());
          if (msg.type === "set_task_title") {
            titleWriteId ??= msg.correlation_id;
            if (msg.title === laterTitle) sawLaterWrite = true;
          }
          if (msg.type === "message")
            outgoing.push({
              correlation_id: msg.correlation_id,
              content: msg.content,
            });
          if (
            heldOriginalFrames &&
            (heldOriginalFrames.length > 0 || msg.type === "set_task_title")
          )
            heldOriginalFrames.push(() => server.send(raw));
          else server.send(raw);
        });
        server.onMessage((raw) => {
          const msg = JSON.parse(raw.toString());
          if (
            msg.type === "task_write_result" &&
            msg.correlation_id === titleWriteId
          )
            sawDraftTitleResult = true;
          if (
            msg.type === "cydo/submission_duplicate" &&
            msg.browser_nonce === peerSubmission?.correlation_id
          )
            sawDuplicate = true;
          socket.send(raw);
        });
      },
    );

    await enterSession(page);
    const composer = page.locator(".input-textarea:visible");
    await composer.fill(original);
    await expect(page).toHaveURL(/\/task\/\d+/);
    await taskDetailsToggle(page).click();
    await page
      .getByRole("textbox", { name: "Title", exact: true })
      .fill("Waiting title");
    await expect.poll(() => heldOriginalFrames!.length).toBeGreaterThan(0);
    await taskDetailsToggle(page).click();
    await page.locator(".btn-send:visible").click();
    await expect(composer).toBeDisabled();

    const peer = await context.newPage();
    watchHistoryErrors(peer);
    await peer.routeWebSocket(
      (url) => url.pathname === "/_/ws",
      (socket) => {
        const server = socket.connectToServer();
        socket.onMessage((raw) => {
          const msg: WsMessage = JSON.parse(raw.toString());
          if (msg.type === "message")
            peerSubmission ??= {
              correlation_id: msg.correlation_id,
              content: msg.content,
            };
          server.send(raw);
        });
        // Keep the shared outbox entry pending by delaying peer receipts.
        server.onMessage((raw) => {
          if (
            heldPeerFrames &&
            (heldPeerFrames.length > 0 ||
              (peerSubmission &&
                raw.toString().includes(peerSubmission.correlation_id)))
          )
            heldPeerFrames.push(() => socket.send(raw));
          else socket.send(raw);
        });
      },
    );
    await peer.goto(page.url());
    await sendMessage(peer, peerText);
    const error = page.locator(".command-error-dialog");
    await expect(error).toContainText(
      "The task was started from another tab. This message was not sent.",
    );
    await expect(composer).toHaveValue(original);
    expect(sawDraftTitleResult).toBe(false);
    const originalFramesToRelease = heldOriginalFrames!;
    heldOriginalFrames = undefined;
    for (const deliver of originalFramesToRelease) deliver();
    await expect.poll(() => sawDraftTitleResult).toBe(true);
    await expect.poll(() => heldPeerFrames!.length).toBeGreaterThan(0);
    await expect
      .poll(() =>
        outgoing.some(
          (frame) => frame.correlation_id === peerSubmission?.correlation_id,
        ),
      )
      .toBe(true);
    const framesToRelease = heldPeerFrames!;
    heldPeerFrames = undefined;
    for (const deliver of framesToRelease) deliver();
    await expect.poll(() => sawDuplicate).toBe(true);

    // The next title result checkpoints handling of the draft title result.
    await error.getByRole("button", { name: "Dismiss" }).click();
    const titleButton = page.locator("button.task-bar-title:visible");
    const titleInput = page.getByRole("textbox", { name: "Title", exact: true });
    const saveTitle = page.getByRole("button", { name: "Save", exact: true });
    await titleButton.click();
    await titleInput.fill(checkpointTitle);
    await saveTitle.click();
    await expect(titleButton).toHaveText(checkpointTitle);
    await expect(titleInput).toBeHidden();
    await expect(composer).toHaveValue(original);

    await expect(assistantText(page, peerText)).toBeVisible({
      timeout: responseTimeout(agentType),
    });
    await flushRendering(page);
    // Observe a later outgoing frame on the same socket before checking Sends.
    await titleButton.click();
    await titleInput.fill(laterTitle);
    await saveTitle.click();
    await expect.poll(() => sawLaterWrite).toBe(true);
    await expect(composer).toHaveValue(original);
    expect(peerSubmission).toEqual({
      correlation_id: expect.any(String),
      content: [{ type: "text", text: peerText }],
    });
    expect(
      outgoing.filter((frame) =>
        JSON.stringify(frame.content).includes(original),
      ),
    ).toEqual([]);
    for (const frame of outgoing) expect(frame).toEqual(peerSubmission);

    await expect(assistantText(peer, peerText)).toBeVisible({
      timeout: responseTimeout(agentType),
    });
    expect(historyErrors).toEqual([]);
    console.log(
      `Original tab replayed ${peerSubmission!.correlation_id} and received cydo/submission_duplicate. Both tabs displayed the peer reply without history errors.`,
    );

    await peer.reload();
    const history = peer.locator(".message.user-message:visible");
    await expect(history).toHaveCount(1);
    await expect(history).toContainText(peerText);
    expect(historyErrors).toEqual([]);
  },
);

// Codex tasks refuse image attachments, so the composer disables attaching.
test("settings stay locked during an attached Send", { tag: "@no-codex" }, async ({ page }) => {
  const errors: string[] = [];
  page.on("pageerror", (error) => errors.push(error.message));
  const titleWrites: string[] = [];
  let submitted: unknown;
  let titleId: string | undefined;
  let release: (() => void) | undefined;
  await page.routeWebSocket(
    (url) => url.pathname === "/_/ws",
    (socket) => {
      const server = socket.connectToServer();
      socket.onMessage((raw) => {
        const frame = JSON.parse(raw.toString());
        if (frame.type === "set_task_title") {
          titleId = frame.correlation_id;
          titleWrites.push(frame.title);
        }
        if (frame.type === "message") submitted = frame.content;
        server.send(raw);
      });
      server.onMessage((raw) => {
        const frame = JSON.parse(raw.toString());
        if (
          frame.type === "task_write_result" &&
          frame.correlation_id === titleId &&
          !release
        )
          release = () => socket.send(raw);
        else socket.send(raw);
      });
    },
  );
  await enterSession(page);
  await taskDetailsToggle(page).click();
  await page
    .getByRole("textbox", { name: "Title", exact: true })
    .fill("Only a title");
  await expect.poll(() => release !== undefined).toBe(true);
  await expect(page).toHaveURL(/\/task\/\d+/);
  await page
    .locator(".input-textarea:visible")
    .fill("This message keeps its selected settings");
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
  const preview = page.locator(".image-preview img");
  await expect(preview).toBeVisible();
  await expect(preview).toHaveAttribute("src", /^\/_\/api\/draft-image\?/);
  const imageId = new URL(
    (await preview.getAttribute("src"))!,
    page.url(),
  ).searchParams.get("id");
  expect(imageId).toBeTruthy();
  await page.locator(".btn-send:visible").click();
  await expect(page.locator(".input-textarea:visible")).toBeDisabled();
  await taskDetailsToggle(page).click();
  const reset = page.getByRole("button", { name: "Reset Title", exact: true });
  await expect(reset).toBeDisabled();
  release!();
  await expect.poll(() => submitted).toBeDefined();
  expect(submitted).toEqual(
    expect.arrayContaining([{ type: "draft_image", id: imageId }]),
  );
  const launchedTitle = await page
    .locator(".task-bar-title:visible")
    .getAttribute("title");
  expect(errors).toEqual([]);
  expect(launchedTitle).toBe("Only a title");
  expect(titleWrites).toEqual(["Only a title"]);
});
