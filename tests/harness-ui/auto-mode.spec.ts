import {
  test,
  expect,
  enterSession,
  sendMessage,
  responseTimeout,
  assistantText,
  currentTaskTid,
  historyPathForTask,
  readHistoryFile,
} from "./fixtures";

// The mock API's classifier flags tool calls that mention AUTO_MODE_FLAG.

test.describe("Classifier retry", () => {
  test.use({
    cydoConfig: `default_agent: claude
agents:
  claude:
    permissions:
      auto_mode: true
workspaces:
  local:
    root: /tmp/cydo-test-workspace
`,
  });

  // Claude-only: auto mode and its classifier denials are a Claude CLI
  // permission mode.
  test(
    "auto mode: approving a classifier denial lets the agent retry",
    { tag: "@claude-only" },
    async ({ page, agentType }) => {
      await enterSession(page);
      await sendMessage(page, "run command echo AUTO_MODE_FLAG blocked");

      const denial = page.locator(".tool-denial");
      await expect(denial).toContainText(
        "mock classifier: the call mentions AUTO_MODE_FLAG",
        { timeout: responseTimeout(agentType) },
      );
      await expect(assistantText(page, "Done.")).toBeVisible({
        timeout: responseTimeout(agentType),
      });

      await denial.locator(".approve-retry-btn").click();
      await expect(denial.locator(".approve-retry-btn")).toBeDisabled();
      // The approval is a CyDo system message, sent on the person's behalf.
      const approval = page.locator(".result-divider.system-user-message", {
        hasText: "Approve and retry",
      });
      await expect(approval).toBeVisible({ timeout: responseTimeout(agentType) });
      await approval.click();
      await expect(
        page.locator(".message.user-message.system-user-expanded", {
          hasText:
            'Permission granted for this exact command only, as one whole string: "echo AUTO_MODE_FLAG blocked".',
        }),
      ).toBeVisible();

      // The session file records both the typed message and the approval as
      // the person's.
      const historyPath = historyPathForTask(currentTaskTid(page));
      const userRows = () =>
        readHistoryFile(historyPath)
          .split("\n")
          .filter(Boolean)
          .map((line) => JSON.parse(line))
          .filter(
            (row) =>
              row.type === "user" && typeof row.message?.content === "string",
          );
      await expect
        .poll(() =>
          userRows().find((row) =>
            row.message.content.includes("Permission granted"),
          ),
        )
        .toMatchObject({ origin: { kind: "human" } });
      expect(
        userRows().find((row) =>
          row.message.content.includes("run command echo AUTO_MODE_FLAG blocked"),
        ),
      ).toMatchObject({ origin: { kind: "human" } });

      // Calls the classifier does not flag run without asking anyone.
      await sendMessage(page, "run command echo auto-mode-allowed");
      await expect(
        page
          .locator(".tool-call", { hasText: "echo auto-mode-allowed" })
          .locator(".tool-result"),
      ).toContainText("auto-mode-allowed", {
        timeout: responseTimeout(agentType),
      });
      await expect(page.locator(".permission-prompt-form")).toHaveCount(0);
    },
  );
});

test.describe("Permission policy precedence", () => {
  test.use({
    cydoConfig: `default_agent: claude
workspaces:
  local:
    root: /tmp/cydo-test-workspace
    permissions:
      auto_mode: true
      policy: '{{ "ask" if tool_name == "Bash" else "auto" }}'
`,
  });

  // Claude-only: auto mode and its classifier denials are a Claude CLI
  // permission mode.
  test(
    "auto mode: the permission policy rules before the classifier",
    { tag: "@claude-only" },
    async ({ page, agentType }) => {
      await enterSession(page);
      await sendMessage(page, "run command echo AUTO_MODE_FLAG asked");

      // The policy asks a person; the classifier never gets to block the call.
      const form = page.locator(".permission-prompt-form");
      await expect(form).toBeVisible({ timeout: responseTimeout(agentType) });
      await page.locator(".permission-allow-btn").click();
      await expect(form).not.toBeVisible();
      await expect(
        page
          .locator(".tool-call", { hasText: "echo AUTO_MODE_FLAG asked" })
          .locator(".tool-result"),
      ).toContainText("AUTO_MODE_FLAG asked", {
        timeout: responseTimeout(agentType),
      });
      await expect(page.locator(".tool-denial")).toHaveCount(0);
    },
  );
});
