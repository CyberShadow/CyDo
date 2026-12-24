import {
  test,
  expect,
  enterSession,
  sendMessage,
  responseTimeout,
  assistantText,
} from "./fixtures";

test.describe("Countdown", () => {
  test.use({
    cydoConfig: `default_agent: claude
workspaces:
  local:
    root: /tmp/cydo-test-workspace
    permissions:
      policy: ask
      prompt_timeout: 3600
`,
  });

  // Claude only: drives the Claude can_use_tool permission control request
  // (c1bc1d57).
  test("permission_policy ask: Allow button approves the tool call", { tag: "@claude-only" }, async ({
    page,
    agentType,
  }) => {
    await enterSession(page);
    await sendMessage(
      page,
      "run command echo ask-allow-test > test-ask-allow.md",
    );

    // The permission prompt form must appear. The CLI itself would run this
    // write unasked; only the policy asks, and the prompt says so.
    const form = page.locator(".permission-prompt-form");
    await expect(form).toBeVisible({ timeout: responseTimeout(agentType) });
    await expect(form.locator(".permission-prompt-reason")).toHaveText(
      "The CyDo permission policy asks a person",
    );
    // It takes the input box's place at the bottom, as AskUserQuestion does.
    const box = await form.boundingBox();
    expect(box && box.y + box.height).toBe(page.viewportSize()?.height);
    // The automatic denial countdown is shown and can be cancelled.
    await expect(page.locator(".permission-prompt-timeout")).toContainText(
      /^Denied automatically in \d{1,2}:[0-5]\d$/,
    );

    await expect(
      form.getByRole("button", {
        name: "Cancel the automatic denial and wait for your answer",
      }),
    ).toBeEnabled();

    // The tool call shows it awaits the decision.
    const toolCall = page.locator(".tool-call", { hasText: "ask-allow-test" });
    await expect(toolCall.locator(".tool-icon-asked")).toBeVisible();

    // Click Allow — the backend sends allow back to Claude, which runs the command.
    await page.locator(".permission-allow-btn").click();

    // Form disappears once the server records the answer.
    await expect(form).not.toBeVisible();

    // Session completes with "Done." from the mock LLM.
    await expect(assistantText(page, "Done.")).toBeVisible({
      timeout: responseTimeout(agentType),
    });
    await expect(toolCall.locator(".tool-icon-asked")).toHaveCount(0);
    // Claude's echoes of CyDo's answers mark the calls, not the transcript.
    await expect(page.locator(".control-response-message")).toHaveCount(0);
  });
});

test.describe("Manual denial", () => {
  test.use({
    cydoConfig: `default_agent: claude
workspaces:
  local:
    root: /tmp/cydo-test-workspace
    permissions:
      policy: ask
      prompt_timeout: 0
`,
  });

  // Claude only: drives the Claude can_use_tool permission control request
  // (c1bc1d57).
  test("permission_policy ask: Deny button blocks the tool call", { tag: "@claude-only" }, async ({
    page,
    agentType,
  }) => {
    await enterSession(page);
    await sendMessage(
      page,
      "run command echo ask-deny-test > .claude/test-ask-deny.md",
    );

    // The permission prompt form must appear.
    const form = page.locator(".permission-prompt-form");
    await expect(form).toBeVisible({ timeout: responseTimeout(agentType) });

    // First click on Deny reveals the reason textarea.
    await page.locator(".permission-deny-btn").click();
    // Second click confirms the denial.
    await page.locator(".permission-deny-btn").click();

    // Form disappears after response.
    await expect(form).not.toBeVisible();

    // Session completes with "Done." from the mock LLM after the denied tool_result.
    await expect(assistantText(page, "Done.")).toBeVisible({
      timeout: responseTimeout(agentType),
    });
  });
});

test.describe("Expiry", () => {
  test.use({
    cydoConfig: `default_agent: claude
workspaces:
  local:
    root: /tmp/cydo-test-workspace
    permissions:
      policy: ask
      prompt_timeout: 1
`,
  });

  // Claude-only: permission prompts go through the Claude CLI's can_use_tool
  // control request.
  test("permission_policy ask: an unanswered prompt denies the call after the timeout", { tag: "@claude-only" }, async ({
    page,
    agentType,
  }) => {
    await enterSession(page);
    await sendMessage(
      page,
      "run command echo ask-timeout-test > .claude/test-ask-timeout.md",
    );

    // Nobody answers: the prompt goes away and the agent hears the denial.
    await expect(
      page.locator(".tool-call", { hasText: "echo ask-timeout-test" }),
    ).toContainText("nobody answered the permission prompt within 1 sec", {
      timeout: responseTimeout(agentType),
    });
    await expect(page.locator(".permission-prompt-form")).toHaveCount(0);
    await expect(assistantText(page, "Done.")).toBeVisible({
      timeout: responseTimeout(agentType),
    });
  });
});

test.describe("Cancel automatic denial", () => {
  test.use({
    cydoConfig: `default_agent: claude
workspaces:
  local:
    root: /tmp/cydo-test-workspace
    permissions:
      policy: ask
      prompt_timeout: 3600
`,
  });

  // Claude-only: exercises the Claude CLI can_use_tool permission request.
  test("permission_policy ask: cancelling the timeout lets the user allow the call", { tag: "@claude-only" }, async ({
    page,
    agentType,
  }) => {
    await enterSession(page);
    await sendMessage(page, "run command echo keep-waiting-result | base64");

    const form = page.locator(".permission-prompt-form");
    await expect(form).toBeVisible({ timeout: responseTimeout(agentType) });
    await form
      .getByRole("button", {
        name: "Cancel the automatic denial and wait for your answer",
      })
      .click();
    await expect(form.locator(".permission-prompt-timeout")).toHaveCount(0);

    await form.getByRole("button", { name: "Allow", exact: true }).click();
    await expect(form).not.toBeVisible();
    await expect(
      page.locator(".tool-result", { hasText: "a2VlcC13YWl0aW5nLXJlc3VsdAo=" }),
    ).toBeVisible({ timeout: responseTimeout(agentType) });
  });
});

test.describe("Default policy", () => {
  test.use({
    cydoConfig: `default_agent: claude
workspaces:
  local:
    root: /tmp/cydo-test-workspace
    permissions:
      prompt_timeout: 0
`,
  });

  // Claude-only: permission prompts go through the Claude CLI's can_use_tool
  // control request.
  test("default policy: a call the CLI's safety checks flag asks a person", { tag: "@claude-only" }, async ({
    page,
    agentType,
  }) => {
    await enterSession(page);
    await sendMessage(page, "run command cat README.md | rm -rf /");

    // Everything else runs unasked; this one waits, saying why.
    const form = page.locator(".permission-prompt-form");
    await expect(form).toBeVisible({ timeout: responseTimeout(agentType) });
    await expect(form.locator(".permission-prompt-reason")).toContainText(
      "Dangerous rm operation",
    );

    // Never allow it: the command would really run.
    await page.locator(".permission-deny-btn").click();
    await page.locator(".permission-deny-btn").click();
    await expect(form).not.toBeVisible();

    await expect(assistantText(page, "Done.")).toBeVisible({
      timeout: responseTimeout(agentType),
    });
  });
});

test.describe("Reconnect during permission handoff", () => {
  test.use({
    cydoConfig: `default_agent: claude
workspaces:
  local:
    root: /tmp/cydo-test-workspace
    permissions:
      policy: ask
      prompt_timeout: 3600
`,
  });

  // Claude exposes the permission form and delivers a native tool result after approval.
  test(
    "does not bring back an answered permission prompt across a reconnect",
    { tag: "@claude-only" },
    async ({ page, agentType }) => {
      const timeout = responseTimeout(agentType);
      let holdNotifications = false;
      let close: (() => Promise<void>) | undefined;
      let readyToResume: (() => void) | undefined;
      let submitted = false;
      let resuming = false;
      let resumed = false;
      let snapshotHeld = false;
      let release = false;
      const held: (() => void)[] = [];
      await page.routeWebSocket(
        (url) => url.pathname === "/_/ws",
        (socket) => {
          const reconnect = resuming;
          const server = socket.connectToServer();
          close = () => socket.close();
          socket.onMessage((payload) => {
            const frame = JSON.parse(payload.toString());
            if (frame.type === "permission_prompt_response") {
              submitted = true;
              holdNotifications = true;
            }
            if (reconnect && frame.type === "request_history" && frame.resume) {
              readyToResume = () => server.send(payload);
              return;
            }
            server.send(payload);
          });
          server.onMessage((payload) => {
            if (!reconnect && holdNotifications) return;
            const { type } = JSON.parse(payload.toString());
            if (resumed && !release) {
              if (type === "task_state") snapshotHeld = true;
              held.push(() => socket.send(payload));
              return;
            }
            if (type === "task_history_resume") resumed = true;
            socket.send(payload);
          });
        },
      );

      await enterSession(page);
      await sendMessage(
        page,
        "run command echo permission-handoff > handoff.md",
      );
      const form = page.locator(".permission-prompt-form");
      await expect(form).toBeVisible({ timeout });
      await form.locator(".permission-allow-btn").click();
      await expect.poll(() => submitted).toBe(true);
      await expect(form.locator(".permission-allow-btn")).toHaveText(
        "Sending…",
      );
      await expect(form.locator(".permission-allow-btn")).toBeDisabled();
      resuming = true;
      await close!();
      await expect.poll(() => readyToResume).toBeDefined();
      await expect(page.locator(".session-loading:visible")).toBeVisible({
        timeout,
      });
      await expect(form).toHaveCount(0);
      await expect(page.getByText("Sending…")).toHaveCount(0);
      readyToResume!();
      await expect.poll(() => snapshotHeld, { timeout }).toBe(true);
      await expect(
        page.locator(".message.user-message", {
          hasText: "permission-handoff",
        }),
      ).toBeVisible({ timeout });
      await expect(form).toHaveCount(0);
      await expect(page.getByText("Sending…")).toHaveCount(0);
      release = true;
      for (const forward of held.splice(0)) forward();
      await expect(assistantText(page, "Done.")).toBeVisible({ timeout });
      expect(resumed).toBe(true);
      await expect(form).toHaveCount(0);
      await expect(page.getByText("Sending…")).toHaveCount(0);
    },
  );
});
