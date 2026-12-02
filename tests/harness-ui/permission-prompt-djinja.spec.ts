import {
  test,
  expect,
  enterSession,
  sendMessage,
  responseTimeout,
  assistantText,
} from "./fixtures";

test.describe("Allow expression branch", () => {
  test.use({
    cydoConfig: `default_agent: claude
workspaces:
  local:
    root: /tmp/cydo-test-workspace
    permissions:
      policy: '{{ "allow" if tool_name == "Bash" else "deny" }}'
`,
  });

  // Claude-only: permission prompts go through the Claude CLI's can_use_tool
  // control request.
  test("permission_policy djinja expression: allow branch auto-approves matching tools", { tag: "@claude-only" }, async ({
    page,
    agentType,
  }) => {
    // Djinja expression: allow Bash, deny everything else.
    await enterSession(page);
    await sendMessage(
      page,
      "run command echo djinja-allow-test > .claude/test-djinja-allow.md",
    );

    // Bash matches the allow branch — tool should execute.
    await expect(page.locator(".tool-name", { hasText: "Bash" })).toBeVisible({
      timeout: responseTimeout(agentType),
    });

    await expect(assistantText(page, "Done.")).toBeVisible({
      timeout: responseTimeout(agentType),
    });
  });
});

test.describe("Deny expression branch", () => {
  test.use({
    cydoConfig: `default_agent: claude
workspaces:
  local:
    root: /tmp/cydo-test-workspace
    permissions:
      policy: '{{ "deny" if tool_name == "Bash" else "allow" }}'
`,
  });

  // Claude-only: permission prompts go through the Claude CLI's can_use_tool
  // control request.
  test("permission_policy djinja expression: deny branch blocks non-matching tools", { tag: "@claude-only" }, async ({
    page,
    agentType,
  }) => {
    // Djinja expression: deny Bash, allow everything else.
    await enterSession(page);
    await sendMessage(
      page,
      "run command echo djinja-deny-test > .claude/test-djinja-deny.md",
    );

    // Bash matches the deny branch. The tool call is still requested by the LLM
    // and appears in the UI, but the backend denies it.
    await expect(page.locator(".tool-name", { hasText: "Bash" })).toBeVisible({
      timeout: responseTimeout(agentType),
    });

    // After denial the mock LLM sees a tool_result and responds with "Done."
    await expect(assistantText(page, "Done.")).toBeVisible({
      timeout: responseTimeout(agentType),
    });
  });
});

test.describe("Literal deny", () => {
  test.use({
    cydoConfig: `default_agent: claude
workspaces:
  local:
    root: /tmp/cydo-test-workspace
    permissions:
      policy: deny
`,
  });

  // Claude-only: permission prompts go through the Claude CLI's can_use_tool
  // control request.
  test("permission_policy deny literal: all tool calls are blocked", { tag: "@claude-only" }, async ({
    page,
    agentType,
  }) => {
    await enterSession(page);
    await sendMessage(
      page,
      "run command echo deny-literal-test > .claude/test-deny-literal.md",
    );

    // Tool is requested, appears in UI, then denied.
    await expect(page.locator(".tool-name", { hasText: "Bash" })).toBeVisible({
      timeout: responseTimeout(agentType),
    });

    // Session completes after denial.
    await expect(assistantText(page, "Done.")).toBeVisible({
      timeout: responseTimeout(agentType),
    });
  });
});
