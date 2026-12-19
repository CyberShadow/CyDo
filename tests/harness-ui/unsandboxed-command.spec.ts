import {
  test,
  expect,
  enterSession,
  sendMessage,
  responseTimeout,
  assistantText,
} from "./fixtures";
import { writeTestConfig } from "../lib/config";

test.use({
  backendEnv: async ({ agentType }, use) => {
    if (agentType === "claude") {
      writeTestConfig(
        "/tmp/playwright-home/.config/cydo/config.yaml",
        `default_agent: claude
workspaces:
  local:
    root: /tmp/cydo-test-workspace
    permissions:
      policy: "{{ 'ask' if tool_name == 'mcp__cydo__UnsandboxedCommand' else 'allow' }}"
`,
      );
    }
    await use({ SHELL: "/bin/sh", CYDO_E2E_HOST_MARKER: "host-env-marker" });
  },
});

test("approve a host command and see its output", async ({
  page,
  agentType,
}) => {
  const prompts: string[] = [];
  page.on("websocket", (ws) => {
    ws.on("framereceived", ({ payload }) => {
      let message: { type?: string; tool_use_id?: string; tool_name?: string };
      try {
        message = JSON.parse(payload.toString());
      } catch {
        return;
      }
      if (message.type === "permission_prompt" && message.tool_use_id)
        prompts.push(message.tool_name ?? "");
    });
  });

  await enterSession(page);
  const command = `printf '%s:' "$CYDO_E2E_HOST_MARKER"; pwd`;
  await sendMessage(page, `run unsandboxed command ${command}`);

  const timeout = responseTimeout(agentType);
  const form = page.locator(".permission-prompt-form");
  await expect(form).toBeVisible({ timeout });
  await expect(form.locator(".permission-prompt-tool")).toHaveText(
    "UnsandboxedCommand",
  );
  await expect(
    form.getByText(
      "Check the host execution context outside the task sandbox",
      {
        exact: true,
      },
    ),
  ).toBeVisible();
  await expect(form.locator("pre").filter({ hasText: command })).toHaveText(
    command,
  );
  await expect(form.locator(".tool-subtitle-path")).toHaveText(
    "/tmp/cydo-test-workspace",
  );
  await expect(
    form.locator(".tool-subtitle-tag").getByText("540s", { exact: true }),
  ).toBeVisible();

  await expect(form.locator(".permission-prompt-reason")).toHaveText(
    "Runs outside the sandbox with CyDo's environment · /bin/sh",
  );

  await form.locator(".permission-allow-btn").click();
  await expect(form).toHaveCount(0);
  await expect(page.locator(".permission-prompt-sending")).toHaveCount(0);
  await expect(page.locator(".tool-result-container")).toContainText(
    "host-env-marker:/tmp/cydo-test-workspace",
    { timeout },
  );
  await expect(assistantText(page, "Done.")).toBeVisible({ timeout });
  await expect
    .poll(() => prompts, { timeout })
    .toEqual(["UnsandboxedCommand"]);
});
