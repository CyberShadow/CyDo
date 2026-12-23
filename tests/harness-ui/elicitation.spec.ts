import { copyFileSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import type { AgentDialogMessage } from "../../web/src/generated/protocol";
import { enterSession, expect, sendMessage, test } from "./fixtures";

const repo = "/tmp/cydo-test-workspace";
const replyLog = join(repo, "elicitation-replies.jsonl");

function installServer() {
  const script = join(repo, "elicitation-mcp-fixture.mjs");
  copyFileSync("elicitation-mcp-fixture.mjs", script);
  writeFileSync(
    join(repo, ".mcp.json"),
    JSON.stringify({
      mcpServers: {
        fx: {
          command: process.execPath,
          args: [script],
          env: { FIXTURE_LOG: replyLog },
        },
      },
    }),
  );
  writeFileSync(
    join(repo, ".claude/settings.local.json"),
    JSON.stringify({ enableAllProjectMcpServers: true }),
  );
}

// Claude-only: only Claude's driver handles MCP elicitation requests so far.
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

// Claude-only: only Claude's driver handles MCP elicitation requests so far.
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
