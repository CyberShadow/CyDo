import { copyFileSync, existsSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import {
  callOpenCodeElicitation,
  installOpenCodeElicitation,
} from "../lib/opencode-elicitation";
import type {
  AgentDialogMessage,
  SetAgentDialogDraftRequest,
} from "../../web/src/generated/protocol";
import {
  assistantText,
  enterSession,
  expect,
  sendMessage,
  test,
  type Page,
} from "./fixtures";

const repo = "/tmp/cydo-test-workspace";
const replyLog = join(repo, "elicitation-replies.jsonl");

function installServer(env: Record<string, string> = {}) {
  const script = join(repo, "elicitation-mcp-fixture.mjs");
  copyFileSync("elicitation-mcp-fixture.mjs", script);
  writeFileSync(
    join(repo, ".mcp.json"),
    JSON.stringify({
      mcpServers: {
        fx: {
          command: process.execPath,
          args: [script],
          env: { FIXTURE_LOG: replyLog, ...env },
        },
      },
    }),
  );
  writeFileSync(
    join(repo, ".claude/settings.local.json"),
    JSON.stringify({ enableAllProjectMcpServers: true }),
  );
}

// Claude-only: exercises Claude's native elicitation protocol.
test(
  "fills in an MCP server's form with keyboard and mouse",
  { tag: "@claude-only" },
  async ({ page }) => {
    installServer();

    const params = {
      mode: "form",
      message: "Describe the **release**",
      requestedSchema: {
        type: "object",
        properties: {
          name: { type: "string", title: "Name", minLength: 2 },
          count: { type: "integer", title: "Count", default: 3 },
          notify: { type: "boolean", title: "Notify" },
          channel: {
            type: "string",
            title: "Channel",
            enum: ["stable", "beta"],
          },
          targets: {
            type: "array",
            title: "Targets",
            items: { type: "string", enum: ["linux", "windows"] },
          },
          at: { type: "string", title: "Time", format: "date-time" },
        },
        required: ["name", "channel"],
      },
    };
    await enterSession(page);
    await sendMessage(
      page,
      `call permissiontool mcp__fx__elicit ${JSON.stringify({ params })}`,
    );

    const form = page.locator(".agent-dialog-form");
    await expect(form.getByText("release")).toBeVisible();
    const timer = form.locator(".permission-prompt-timeout");
    await expect(timer).toHaveText(/^Cancelled automatically in \d:\d\d$/);

    const name = form.getByRole("textbox", { name: "Name" });
    await name.click();
    await page.keyboard.type("R");
    // The first edit stops the countdown.
    await expect(timer).toBeHidden();

    const submit = form.getByRole("button", { name: "Submit" });
    await submit.click();
    await expect(form.getByRole("alert")).toHaveText([
      "At least 2 characters",
      "Required",
    ]);

    await name.click();
    await page.keyboard.press("End");
    await page.keyboard.type("C1");
    await page.keyboard.press("Tab");
    const count = form.getByRole("spinbutton", { name: "Count" });
    await expect(count).toBeFocused();
    // Text the browser cannot read as a number.
    await page.keyboard.press("Control+a");
    await page.keyboard.type("1e");
    await submit.click();
    await expect(
      form.getByRole("alert").filter({ hasText: "Enter a whole number" }),
    ).toBeVisible();
    await count.fill("");
    await count.pressSequentially("12");

    await form.getByRole("checkbox", { name: "Notify" }).focus();
    await page.keyboard.press("Space");
    await form.getByRole("button", { name: "beta" }).click();
    await form.getByRole("button", { name: "windows" }).focus();
    await page.keyboard.press("Enter");
    await form.getByRole("button", { name: "linux" }).click();
    await form.getByLabel("Time").fill("2026-01-02T03:04");
    const at = await page.evaluate(() =>
      new Date("2026-01-02T03:04").toISOString(),
    );
    await expect(form.getByRole("alert")).toHaveCount(0);
    await submit.click();

    await expect(form).toBeHidden();
    const content = {
      name: "RC1",
      count: 12,
      notify: true,
      channel: "beta",
      targets: ["linux", "windows"],
      at,
    };
    await expect(
      page.locator(".tool-call", { hasText: "elicit" }).last(),
    ).toContainText('"action":"accept"');
    expect(JSON.parse(readFileSync(replyLog, "utf8"))).toEqual({
      message: params.message,
      reply: { action: "accept", content },
    });
  },
);

// Claude-only: exercises Claude's native elicitation protocol.
test(
  "keeps a sent form pending when its countdown stops late",
  { tag: "@claude-only" },
  async ({ page }) => {
    installServer();
    // Holds back real frames from the backend, in order.
    let holding = false;
    const held: { frame: AgentDialogMessage; deliver: () => void }[] = [];
    let deadline: number | undefined;
    await page.routeWebSocket(
      (url) => url.pathname === "/_/ws",
      (browser) => {
        const server = browser.connectToServer();
        server.onMessage((payload) => {
          const frame = JSON.parse(payload.toString()) as AgentDialogMessage;
          if (frame.type === "agent_dialog" && frame.deadline_ms !== undefined)
            deadline = frame.deadline_ms;
          if (holding)
            held.push({ frame, deliver: () => browser.send(payload) });
          else browser.send(payload);
        });
      },
    );
    await enterSession(page);
    await sendMessage(
      page,
      `call permissiontool mcp__fx__elicit ${JSON.stringify({
        params: {
          mode: "form",
          message: "Say it once",
          requestedSchema: {
            type: "object",
            properties: { text: { type: "string", title: "Text" } },
          },
        },
      })}`,
    );
    const form = page.locator(".agent-dialog-form");
    const timer = form.locator(".permission-prompt-timeout");
    await expect(timer).toBeVisible();
    await expect.poll(() => deadline).toBeTruthy();

    holding = true;
    await form.getByRole("textbox", { name: "Text" }).fill("first answer");
    const stopped = () =>
      held.findIndex(
        ({ frame }) =>
          frame.type === "agent_dialog" && frame.deadline_ms === undefined,
      );
    await expect.poll(stopped).toBeGreaterThanOrEqual(0);
    await form.getByRole("button", { name: "Submit" }).click();
    const sending = form.getByRole("button", { name: "Sending…" });
    await expect(sending).toBeDisabled();
    // The countdown frame arrives after the answer was sent.
    for (const { deliver } of held.splice(0, stopped() + 1)) deliver();
    await expect(timer).toBeHidden();
    await expect(sending).toBeDisabled();

    holding = false;
    for (const { deliver } of held.splice(0)) deliver();
    await expect(form).toBeHidden();
    // The server has logged its reply once the tool call shows the result.
    await expect(
      page.locator(".tool-call", { hasText: "elicit" }).last(),
    ).toContainText('"action":"accept"');
    expect(JSON.parse(readFileSync(replyLog, "utf8"))).toMatchObject({
      reply: { action: "accept", content: { text: "first answer" } },
    });
  },
);

/** Follow the page's draft writes; `saved` is the newest one the server has
 * acknowledged, unset while it still owes the answer. */
function watchFrames(page: Page) {
  let written: SetAgentDialogDraftRequest | undefined;
  const acknowledged = new Set<string>();
  let historiesReceived = 0;
  page.on("websocket", (socket) => {
    socket.on("framesent", ({ payload }) => {
      const frame = JSON.parse(payload.toString()) as { type: string };
      if (frame.type === "set_agent_dialog_draft")
        written = frame as SetAgentDialogDraftRequest;
    });
    socket.on("framereceived", ({ payload }) => {
      const frame = JSON.parse(payload.toString()) as {
        type?: string;
        correlation_id?: string;
      };
      if (frame.type === "task_write_result")
        acknowledged.add(frame.correlation_id!);
      if (frame.type === "task_history_end") historiesReceived++;
    });
  });
  return {
    saved: () =>
      written && acknowledged.has(written.correlation_id)
        ? written.draft
        : undefined,
    historiesReceived: () => historiesReceived,
  };
}

// Claude-only: exercises Claude's native elicitation protocol.
test(
  "refuses half-typed dates, which empty fields do not announce",
  { tag: "@claude-only" },
  async ({ page }) => {
    installServer();
    await enterSession(page);
    await sendMessage(
      page,
      `call permissiontool mcp__fx__elicit ${JSON.stringify({
        params: {
          mode: "form",
          message: "When?",
          requestedSchema: {
            type: "object",
            properties: {
              day: { type: "string", title: "Day", format: "date" },
              at: { type: "string", title: "Time", format: "date-time" },
            },
          },
        },
      })}`,
    );
    const form = page.locator(".agent-dialog-form");
    const day = form.getByLabel("Day");
    const at = form.getByLabel("Time");
    const submit = form.getByRole("button", { name: "Submit" });
    const alerts = form.getByRole("alert");

    await day.focus();
    await page.keyboard.type("1");
    await at.focus();
    await page.keyboard.type("1");
    await submit.click();
    await expect(alerts).toHaveText([
      "Enter a complete date",
      "Enter a complete date and time",
    ]);

    // Emptying a half-typed field clears its error.
    await day.focus();
    await page.keyboard.press("Delete");
    await expect(alerts).toHaveText(["Enter a complete date and time"]);
    await at.focus();
    await page.keyboard.press("Delete");
    await expect(alerts).toHaveCount(0);

    // So does completing it.
    await day.focus();
    await page.keyboard.type("1");
    await submit.click();
    await expect(alerts).toHaveText(["Enter a complete date"]);
    await day.fill("2026-01-02");
    await expect(alerts).toHaveCount(0);

    await submit.click();
    await expect(form).toBeHidden();
    await expect(
      page.locator(".tool-call", { hasText: "elicit" }).last(),
    ).toContainText('"action":"accept"');
    expect(JSON.parse(readFileSync(replyLog, "utf8"))).toMatchObject({
      reply: { action: "accept", content: { day: "2026-01-02" } },
    });
  },
);

test.describe("Form drafts", () => {
  test.use({
    cydoConfig: `default_agent: claude
workspaces:
  local:
    root: ${repo}
    permissions: {policy: ask, prompt_timeout: 3600}
`,
  });

  // Claude-only: exercises Claude's native elicitation protocol.
  test(
    "keeps typed answers across a reload, another tab and a permission prompt",
    { tag: "@claude-only" },
    async ({ page, context }) => {
      const trigger = join(repo, "elicitation-trigger.json");
      installServer({ ELICIT_TRIGGER: trigger });
      const writes = watchFrames(page);
      await enterSession(page);
      await sendMessage(page, 'reply with "ready"');
      await expect(assistantText(page, "ready")).toBeVisible();
      // A tab that stops hearing from the server before the form is asked
      // keeps its composer, so it can still send a message later.
      let lagging = false;
      const behind = await context.newPage();
      await behind.routeWebSocket(
        (url) => url.pathname === "/_/ws",
        (browser) => {
          const server = browser.connectToServer();
          server.onMessage((payload) => {
            if (!lagging) browser.send(payload);
          });
        },
      );
      await behind.goto(page.url());
      await expect(assistantText(behind, "ready")).toBeVisible();
      lagging = true;
      // Asked outside any tool call, so no permission prompt precedes it.
      const text = (title: string, more: object = {}) => ({
        type: "string",
        title,
        ...more,
      });
      writeFileSync(
        trigger,
        JSON.stringify({
          mode: "form",
          message: "Take your time",
          requestedSchema: {
            type: "object",
            properties: {
              kept: text("Kept", { default: "untouched default" }),
              edited: text("Edited", { default: "old value" }),
              short: text("Short", { minLength: 5 }),
              count: { type: "integer", title: "Count", default: 3 },
              notify: { type: "boolean", title: "Notify" },
            },
          },
        }),
      );

      const controls = (view: Page) => {
        const form = view.locator(".agent-dialog-form");
        return {
          form,
          kept: form.getByRole("textbox", { name: "Kept" }),
          edited: form.getByRole("textbox", { name: "Edited" }),
          short: form.getByRole("textbox", { name: "Short" }),
          count: form.getByRole("spinbutton", { name: "Count" }),
          notify: form.getByRole("checkbox", { name: "Notify" }),
          submit: form.getByRole("button", { name: "Submit" }),
        };
      };
      const { form, kept, edited, short, count, notify, submit } =
        controls(page);
      const badInput = () =>
        count.evaluate(
          (input) => (input as HTMLInputElement).validity.badInput,
        );
      const typePartialNumber = async () => {
        await count.click();
        await page.keyboard.press("Control+a");
        await page.keyboard.type("1e");
      };
      const typed = { edited: "new value", short: "ab" };

      await edited.fill(typed.edited);
      await short.fill(typed.short);
      await typePartialNumber();
      await expect.poll(writes.saved).toEqual({ ...typed, count: "" });
      expect(await badInput()).toBe(true);
      await submit.click();
      await expect(form.getByRole("alert")).toHaveText([
        "At least 5 characters",
        "Enter a whole number",
      ]);
      // The partial text is still there to be completed.
      await count.focus();
      await page.keyboard.press("End");
      await page.keyboard.type("3");
      await expect(count).toHaveValue("1e3");
      expect(
        await count.evaluate(
          (input) => (input as HTMLInputElement).valueAsNumber,
        ),
      ).toBe(1000);
      // Each wait names a draft that differs from the one saved before it.
      await expect.poll(writes.saved).toEqual({ ...typed, count: "1e3" });
      await typePartialNumber();
      await expect.poll(writes.saved).toEqual({ ...typed, count: "" });

      // A second tab shows the draft, and its edit reaches the first one.
      const second = await context.newPage();
      await second.goto(page.url());
      const other = controls(second);
      await expect(other.edited).toHaveValue(typed.edited);
      await expect(other.short).toHaveValue(typed.short);
      await expect(other.kept).toHaveValue("untouched default");
      await expect(other.count).toHaveValue("");
      await other.notify.check();
      await expect(notify).toBeChecked();
      // That update named the number empty, and left its partial text alone.
      expect(await badInput()).toBe(true);
      await second.close();

      const expectTypedText = async () => {
        await expect(edited).toHaveValue(typed.edited);
        await expect(short).toHaveValue(typed.short);
        await expect(kept).toHaveValue("untouched default");
        await expect(notify).toBeChecked();
        // What cannot be read is restored empty, not as the server's default.
        await expect(count).toHaveValue("");
        expect(await badInput()).toBe(false);
      };
      await page.reload();
      await expectTypedText();

      // A permission prompt takes the form's place.
      await short.fill("abcdef");
      typed.short = "abcdef";
      await sendMessage(behind, "run command echo displaced > displaced.txt");
      const permission = page.locator(".permission-prompt-form");
      await expect(permission).toBeVisible();
      await expect(form).toBeHidden();
      await page.locator(".permission-allow-btn").click();
      await expect(permission).toBeHidden();
      await behind.close();
      await expectTypedText();

      await submit.click();
      await expect(form).toBeHidden();
      await expect
        .poll(() => JSON.parse(readFileSync(replyLog, "utf8")) as unknown)
        .toEqual({
          message: "Take your time",
          reply: {
            action: "accept",
            content: {
              kept: "untouched default",
              edited: typed.edited,
              short: typed.short,
              notify: true,
            },
          },
        });
    },
  );
});

test.describe("Form drafts in a windowed history", () => {
  test.use({
    cydoConfig: `default_agent: claude
ui:
  history:
    initial_events: 10
workspaces:
  local:
    root: ${repo}
    permissions: {policy: allow, prompt_timeout: 3600}
`,
  });

  // Claude-only: exercises Claude's native elicitation protocol.
  test(
    "keeps an unsaved answer while loading all history",
    { tag: "@claude-only" },
    async ({ page, context }) => {
      const trigger = join(repo, "elicitation-trigger.json");
      installServer({ ELICIT_TRIGGER: trigger });
      const frames = watchFrames(page);
      await enterSession(page);
      const markers = ["first-turn", "second-turn", "third-turn", "last-turn"];
      for (const marker of markers) {
        await sendMessage(page, `reply with "${marker}"`);
        await expect(assistantText(page, marker)).toBeVisible();
      }
      await page.reload();
      const loadAll = page.getByTestId("history-load-all");
      await expect(loadAll).toBeEnabled();
      await expect(assistantText(page, markers[0]!)).toHaveCount(0);
      writeFileSync(
        trigger,
        JSON.stringify({
          mode: "form",
          message: "Take your time",
          requestedSchema: {
            type: "object",
            properties: { text: { type: "string", title: "Text" } },
          },
        }),
      );
      const answer = page
        .locator(".agent-dialog-form")
        .getByRole("textbox", { name: "Text" });
      await expect(answer).toBeVisible();

      // Stop the page's clock, so that the whole history arrives before the
      // typed text is due to be saved.
      const now = new Date();
      await page.clock.install({ time: now });
      await page.clock.pauseAt(new Date(now.getTime() + 60_000));
      await answer.fill("Still typing");
      const received = frames.historiesReceived();
      await loadAll.click();
      // The page applies frames in animation frames, which the stopped clock
      // runs only when advanced: advance it once they have all arrived.
      await expect.poll(frames.historiesReceived).toBeGreaterThan(received);
      await page.clock.runFor(100);
      await expect(assistantText(page, markers[0]!)).toBeVisible();
      expect(frames.saved()).toBeUndefined();
      await page.clock.runFor(600);
      await page.clock.resume();
      await expect.poll(frames.saved).toEqual({ text: "Still typing" });

      const peer = await context.newPage();
      await peer.goto(page.url());
      await expect(
        peer
          .locator(".agent-dialog-form")
          .getByRole("textbox", { name: "Text" }),
      ).toHaveValue("Still typing");
    },
  );
});

// OpenCode-only: its native reply endpoint can refuse a browser-valid email.
test(
  "keeps both form fields after OpenCode refuses an answer",
  { tag: "@opencode-only" },
  async ({ page }) => {
    installOpenCodeElicitation(repo, replyLog);
    const message = "Enter your release contact";
    await enterSession(page);
    await sendMessage(
      page,
      callOpenCodeElicitation({
        mode: "form",
        message,
        requestedSchema: {
          type: "object",
          properties: {
            email: { type: "string", title: "Email", format: "email" },
            name: { type: "string", title: "Name" },
          },
          required: ["email", "name"],
        },
      }),
    );

    const form = page.locator(".agent-dialog-form");
    await expect(form.getByText(message)).toBeVisible();
    await expect(form.getByRole("button", { name: "Decline" })).toHaveCount(0);
    const email = form.getByRole("textbox", { name: "Email" });
    const name = form.getByRole("textbox", { name: "Name" });
    const submit = form.getByRole("button", { name: "Submit" });
    await name.fill("Release editor");
    await email.fill("user@localhost");
    await submit.click();

    await expect(form.getByRole("alert")).toHaveText(
      "Expected email for form field: email",
    );
    await expect(email).toHaveValue("user@localhost");
    await expect(name).toHaveValue("Release editor");
    expect(existsSync(replyLog)).toBe(false);

    await email.fill("user@example.com");
    await submit.click();
    await expect(form).toBeHidden();
    await expect.poll(() => existsSync(replyLog)).toBe(true);
    expect(JSON.parse(readFileSync(replyLog, "utf8"))).toEqual({
      message,
      reply: {
        action: "accept",
        content: { email: "user@example.com", name: "Release editor" },
      },
    });
  },
);
