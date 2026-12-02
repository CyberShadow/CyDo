import {
  test,
  expect,
  enterSession,
  sendMessage,
  responseTimeout,
  assistantText,
} from "./fixtures";

test.use({
  cydoConfig: `default_agent: claude
workspaces:
  local:
    root: /tmp/cydo-test-workspace
    permissions:
      policy: allow
`,
});

// Claude-only: permission prompts go through the Claude CLI's can_use_tool
// control request.
test("permission_policy allow lets tool calls run unasked", { tag: "@claude-only" }, async ({
  page,
  agentType,
}) => {
  // The policy's PreToolUse hook allows the call, so no prompt appears.
  await enterSession(page);
  await sendMessage(
    page,
    "run command echo permission-allow-test > .claude/test-allow.md",
  );

  // The Bash tool should execute successfully.
  await expect(page.locator(".tool-name", { hasText: "Bash" })).toBeVisible({
    timeout: responseTimeout(agentType),
  });

  // The session should complete with "Done." from the mock LLM.
  await expect(assistantText(page, "Done.")).toBeVisible({
    timeout: responseTimeout(agentType),
  });
});
