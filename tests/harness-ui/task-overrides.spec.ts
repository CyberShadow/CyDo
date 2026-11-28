import { existsSync, readFileSync } from "fs";
import {
  assistantText,
  enterSession,
  expect,
  responseTimeout,
  sendMessage,
  test,
} from "./fixtures";

type CaptureRecord = { model: string; userText: string | null };

function captureRecords(path: string): CaptureRecord[] {
  if (!existsSync(path)) return [];
  return readFileSync(path, "utf8")
    .split("\n")
    .filter(Boolean)
    .map((line) => JSON.parse(line) as CaptureRecord);
}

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
    copilot: "gpt-4.1",
  } as const;
  const timeout = responseTimeout(agentType);
  if (
    agentType !== "claude" &&
    agentType !== "codex" &&
    agentType !== "copilot"
  ) {
    throw new Error(`Unexpected agent type: ${agentType}`);
  }
  const model = models[agentType];
  const capturePath =
    agentType === "codex"
      ? process.env.MOCK_OPENAI_CAPTURE
      : agentType === "claude"
        ? process.env.MOCK_ANTHROPIC_CAPTURE
        : undefined;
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
      .toBe(model);
  };

  await enterSession(page);
  await page
    .getByLabel("Task settings", { exact: true })
    .filter({ visible: true })
    .click();
  await page.getByRole("textbox", { name: "Title", exact: true }).fill(title);
  await page
    .getByRole("combobox", { name: "Model", exact: true })
    .selectOption("custom");
  await page.getByRole("textbox", { name: "Custom model" }).fill(model);
  await sendMessage(page, first);
  await expect(assistantText(page, first)).toBeVisible({ timeout });
  await expect(bar.locator(".task-bar-title")).toHaveText(title);
  await expectModel(first, start, true);

  await bar.getByRole("button", { name: "Kill", exact: true }).click();
  await bar.getByRole("button", { name: "Resume", exact: true }).click();
  const resumeStart = capturePath ? captureRecords(capturePath).length : 0;
  await sendMessage(page, resumed);
  await expect(assistantText(page, resumed)).toBeVisible({ timeout });
  await expectModel(resumed, resumeStart, false);
});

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

// The fixture configures both Claude agents and their privileged override policies.
restrictedTest(
  "a refused picker must preserve a peer model edit",
  { tag: "@claude-only" },
  async ({ page, context }) => {
    let releasePicker: (() => void) | undefined;
    let peerObserved = false;
    const replacements: Record<string, unknown>[] = [];
    await page.routeWebSocket((url) => url.pathname === "/ws", (browserSocket) => {
      const serverSocket = browserSocket.connectToServer();
      browserSocket.onMessage((frame) => {
        const message = JSON.parse(frame.toString());
        if (message.type === "set_entry_point") {
          releasePicker = () => serverSocket.send(frame);
          return;
        }
        if (message.type === "set_task_overrides")
          replacements.push(message.overrides);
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
    });
    const openSettings = (p: typeof page) =>
      p
        .getByLabel("Task settings", { exact: true })
        .filter({ visible: true })
        .click();
    await enterSession(page);
    await openSettings(page);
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
    await page.locator(".agent-picker").selectOption("restricted");
    await expect(
      page.getByRole("button", { name: "Edit template" }),
    ).toHaveCount(0);
    await expect(
      page.getByRole("button", { name: "Reset template" }),
    ).toBeEnabled();

    const peer = await context.newPage();
    await peer.goto(page.url());
    await openSettings(peer);
    await expect(
      peer.getByRole("button", { name: "Reset template" }),
    ).toBeVisible();
    await page.locator(".task-type-row", { hasText: "blank" }).click();
    await expect.poll(() => releasePicker !== undefined).toBe(true);
    const model = page.getByRole("combobox", { name: "Model", exact: true });
    await expect(model).toBeDisabled();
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
  await page.routeWebSocket((url) => url.pathname === "/ws", (socket) => {
    const server = socket.connectToServer();
    socket.onMessage((raw) => {
      const message = JSON.parse(raw.toString());
      if (message.type === "set_task_title") writes++;
      if (message.type === "message") submissions++;
      server.send(raw);
    });
  });
  await enterSession(page);
  const settings = page.locator("details.task-settings > summary:visible");
  await settings.click();
  await page
    .getByRole("textbox", { name: "Title", exact: true })
    .fill("x".repeat(200));
  const error = page
    .getByRole("alert")
    .filter({ hasText: "Title must be under 200 characters" });
  await expect(error).toBeVisible();
  await page
    .locator(".input-box textarea:visible")
    .fill("This draft is ready to send");
  await settings.click();
  await expect(error).toBeHidden();
  await expect(settings).toContainText(" · error");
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
  await send.click();
  await expect.poll(() => submissions).toBe(1);
});

test("a U+FEFF-only title survives draft reload", async ({ page }) => {
  const title = "\ufeff";
  let persisted = false;
  let cleared = false;
  await page.routeWebSocket((url) => url.pathname === "/ws", (socket) => {
    const server = socket.connectToServer();
    server.onMessage((raw) => {
      const frame = JSON.parse(raw.toString());
      if (frame.type === "title_update" && frame.title === title)
        persisted = true;
      if (frame.type === "title_update" && frame.title === "") cleared = true;
      socket.send(raw);
    });
  });
  await enterSession(page);
  const settings = page.locator("details.task-settings > summary:visible");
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
  await expect(settings).toContainText("Settings · title");
  await settings.click();
  await expect(input).toHaveValue(title);
  await expect(reset).toBeVisible();
  await expect(page.locator(".input-textarea:visible")).toHaveValue("");
  const taskUrl = page.url();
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
  await reset.click();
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
  await page.routeWebSocket((url) => url.pathname === "/ws", (socket) => {
    const server = socket.connectToServer();
    socket.onMessage((raw) => {
      const frame = JSON.parse(raw.toString());
      if (frame.type === "set_task_title") titleWriteId = frame.correlation_id;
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
        if (frame.type === "draft_updated" && frame.new_draft === peerText)
          observedPeer = true;
        socket.send(raw);
      }
    });
  });
  await enterSession(page);
  const input = page.locator(".input-box textarea:visible");
  await input.fill(original);
  await expect(page).toHaveURL(/\/task\/\d+/);
  await page.locator("details.task-settings > summary:visible").click();
  await page.getByRole("textbox", { name: "Title", exact: true }).fill("Title");
  await expect.poll(() => release !== undefined).toBe(true);
  await page.locator(".btn-send:visible").click();
  await expect(input).toBeDisabled();
  const peer = await context.newPage();
  await peer.goto(page.url());
  await peer.locator(".input-box textarea:visible").fill(peerText);
  await expect.poll(() => observedPeer).toBe(true);
  await expect(input).toHaveValue(original);
  release!();
  await expect.poll(() => firstMessage, { timeout: 5000 }).toBeDefined();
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
  await page.routeWebSocket((url) => url.pathname === "/ws", (socket) => {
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
      if (frame.type === "draft_updated" && frame.new_draft === peerText)
        observedPeer = true;
      socket.send(raw);
    });
  });
  await enterSession(page);
  const input = page.locator(".input-box textarea:visible");
  await input.fill(original);
  await expect(page).toHaveURL(/\/task\/\d+/);
  await expect.poll(() => textSaved).toBe(true);
  await page.locator("details.task-settings > summary:visible").click();
  await page
    .getByRole("textbox", { name: "Title", exact: true })
    .fill("x".repeat(200));
  await expect.poll(() => release !== undefined).toBe(true);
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
  await page.locator(".btn-send:visible").click();
  await expect.poll(() => outgoingMessages).toEqual([original]);
});

// The peer-start race uses the Claude submission path.
test(
  "a peer start preserves this tab's waiting Send",
  { tag: "@claude-only" },
  async ({ page, context }) => {
    const original = "This message was waiting to send";
    let titleWriteId: string | undefined;
    let release: (() => void) | undefined;
    let sent = 0;
    await page.routeWebSocket((url) => url.pathname === "/ws", (socket) => {
      const server = socket.connectToServer();
      socket.onMessage((raw) => {
        const msg = JSON.parse(raw.toString());
        if (msg.type === "set_task_title") titleWriteId = msg.correlation_id;
        if (msg.type === "message") sent++;
        server.send(raw);
      });
      server.onMessage((raw) => {
        const msg = JSON.parse(raw.toString());
        if (
          msg.type === "task_write_result" &&
          msg.correlation_id === titleWriteId
        )
          release = () => socket.send(raw);
        else socket.send(raw);
      });
    });

    await enterSession(page);
    const composer = page.locator(".input-textarea:visible");
    await composer.fill(original);
    await expect(page).toHaveURL(/\/task\/\d+/);
    await page.locator("details.task-settings > summary:visible").click();
    await page
      .getByRole("textbox", { name: "Title", exact: true })
      .fill("Waiting title");
    await expect.poll(() => release !== undefined).toBe(true);
    await page.locator(".btn-send:visible").click();
    await expect(composer).toBeDisabled();

    const peer = await context.newPage();
    await peer.goto(page.url());
    await sendMessage(peer, "Start this task in the peer tab");
    const error = page.locator(".command-error-dialog");
    await expect(error).toContainText(
      "The task was started from another tab. This message was not sent.",
    );
    await expect(composer).toHaveValue(original);
    release!();
    expect(sent).toBe(0);
  },
);

test("settings stay locked during an attached Send", async ({ page }) => {
  const errors: string[] = [];
  page.on("pageerror", (error) => errors.push(error.message));
  const titleWrites: string[] = [];
  let submitted: unknown;
  let titleId: string | undefined;
  let release: (() => void) | undefined;
  await page.routeWebSocket((url) => url.pathname === "/ws", (socket) => {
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
  });
  await enterSession(page);
  await page.locator("details.task-settings > summary:visible").click();
  await page
    .getByRole("textbox", { name: "Title", exact: true })
    .fill("Only a title");
  await expect.poll(() => release !== undefined).toBe(true);
  await expect(page).toHaveURL(/\/task\/\d+/);
  await page
    .locator(".input-textarea:visible")
    .fill("This message keeps its selected settings");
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
  await expect(page.locator(".image-preview img")).toBeVisible();
  await page.locator(".btn-send:visible").click();
  await expect(page.locator(".input-textarea:visible")).toBeDisabled();
  const reset = page.getByRole("button", { name: "Reset Title", exact: true });
  await expect(reset).toBeDisabled();
  release!();
  await expect.poll(() => submitted).toBeDefined();
  expect(submitted).toEqual(
    expect.arrayContaining([expect.objectContaining({ type: "image" })]),
  );
  const launchedTitle = await page
    .locator(".task-bar-title:visible")
    .getAttribute("title");
  expect(errors).toEqual([]);
  expect(launchedTitle).toBe("Only a title");
  expect(titleWrites).toEqual(["Only a title"]);
});
